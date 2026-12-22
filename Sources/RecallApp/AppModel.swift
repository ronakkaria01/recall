import AppKit
import RecallCore
import SwiftUI

enum SidebarItem: Hashable {
    case activity, all
    case type(TaskType)
    case recurring, paused, failed, completed, history
    case category(String)
}

enum TaskSection: String, CaseIterable, Identifiable {
    case needsYou = "Needs you"
    case overdue = "Overdue"
    case running = "Running"
    case today = "Due today"
    case upcoming = "Upcoming"
    case failed = "Failed"
    case paused = "Paused"
    case completed = "Recently completed"
    var id: Self { self }
}

enum Sheet: Identifiable {
    case capture
    case editor(EditorRequest)
    case reschedule(RecallTask)
    case snooze(RecallTask)

    var id: String {
        switch self {
        case .capture: "capture"
        case .editor(let request): "editor-\(request.task.id)"
        case .reschedule(let task): "reschedule-\(task.id)"
        case .snooze(let task): "snooze-\(task.id)"
        }
    }
}

struct EditorRequest {
    var task: RecallTask
    var isNew: Bool
    /// Where a prefilled draft came from, shown above the form.
    var note: String?
    /// What was asked for but this task will not do.
    var warning: String?
}

/// Everything the lists need, read in one go off the main thread.
private struct Snapshot: Sendable {
    let tasks: [RecallTask], live: [Execution], status: SchedulerStatus, settings: AppSettings

    init(_ store: Store) throws {
        tasks = try store.tasks()
        live = try store.executions(
            statuses: [.queued, .running, .awaitingConfirmation], limit: 1000)
        status = try store.status()
        settings = try store.settings()
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var store: Store?
    /// Why the database could not be opened or read.
    private(set) var problem: String?
    private(set) var tasks: [RecallTask] = []
    private(set) var live: [Execution] = []
    private(set) var status: SchedulerStatus?
    private(set) var settings = AppSettings()
    private(set) var loaded = false
    private(set) var now = Date()
    /// Goes up on every reload, so views that load their own data know when to look again.
    private(set) var revision = 0

    var sidebar: SidebarItem? = .activity
    var selection: String?
    var historySelection: String?
    var sheet: Sheet?
    var search = ""
    private(set) var matches: Set<String>?
    var captureText = ""
    var drafting: Task<Void, Never>?

    @ObservationIgnored var openMainWindow: () -> Void = {}
    @ObservationIgnored private lazy var approvals = ApprovalPopup(model: self)
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var loadAgain = false

    // MARK: Loading

    func start() {
        open()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func open() {
        do {
            let store = try Store.open()
            self.store = store
            problem = nil
            store.signal.observe { [weak self] in MainActor.assumeIsolated { self?.reload() } }
            reload()
        } catch {
            store = nil
            problem = error.localizedDescription
        }
    }

    func reload() {
        guard !loading else {
            loadAgain = true
            return
        }
        loading = true
        Task {
            repeat {
                loadAgain = false
                guard let store else { break }
                do {
                    let snapshot = try await Task.detached { try Snapshot(store) }.value
                    now = Date()
                    tasks = snapshot.tasks
                    live = snapshot.live
                    status = snapshot.status
                    settings = snapshot.settings
                    problem = nil
                    loaded = true
                    revision += 1
                    approvals.update()
                } catch { problem = error.localizedDescription }
            } while loadAgain
            loading = false
        }
    }

    /// Called as the search text changes, and again when the data does.
    func runSearch() async {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let store else {
            matches = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        do {
            matches = Set(try await Task.detached { try store.search(text) }.value.map(\.id))
        } catch { show(error) }
    }

    // MARK: Reading

    func task(_ id: String?) -> RecallTask? { id.flatMap { id in tasks.first { $0.id == id } } }

    var categories: [String] {
        Set(tasks.compactMap(\.category)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    func waiting(_ task: RecallTask) -> Execution? {
        live.first { $0.taskID == task.id && $0.status == .awaitingConfirmation }
    }

    /// The run in progress or in the queue, leaving out retries that are still counting down.
    func active(_ task: RecallTask) -> Execution? {
        live.first {
            $0.taskID == task.id
                && ($0.status == .running || $0.status == .queued && $0.runAfter <= now)
        }
    }

    func retry(_ task: RecallTask) -> Execution? {
        live.first { $0.taskID == task.id && $0.status == .queued && $0.runAfter > now }
    }

    func section(of task: RecallTask) -> TaskSection {
        if active(task) != nil { return .running }
        // Claude can ask for one more run of a paused or finished task, and that question still needs an answer.
        if waiting(task) != nil { return .needsYou }
        if task.status == .completed { return .completed }
        if task.needsApproval { return .needsYou }
        if task.status == .paused { return .paused }
        if task.isOverdue(at: now) { return .overdue }
        if task.lastStatus?.isFailure == true { return .failed }
        guard let due = task.dueAt else {
            return task.schedule.kind == .trigger ? .upcoming : .failed
        }
        return Calendar.current.isDate(due, inSameDayAs: now) ? .today : .upcoming
    }

    /// The tasks behind a sidebar item, grouped, with empty groups left out.
    func groups(for item: SidebarItem) -> [(section: TaskSection, tasks: [RecallTask])] {
        let recent = now.addingTimeInterval(-7 * 86_400)
        let shown = tasks.filter { task in
            if let matches, !matches.contains(task.id) { return false }
            switch item {
            // A search looks everywhere unless the user picked a filter.
            case .activity:
                return matches != nil || section(of: task) == .completed && task.updatedAt > recent
                    || ![.completed, .paused].contains(section(of: task))
            case .all, .history: return true
            case .type(let type): return task.type == type
            case .recurring: return task.schedule.isRecurring && task.status != .completed
            case .paused: return task.status == .paused
            case .failed: return task.lastStatus?.isFailure == true && task.status != .completed
            case .completed: return task.status == .completed
            case .category(let name): return task.category == name
            }
        }
        let bySection = Dictionary(grouping: shown, by: section(of:))
        return TaskSection.allCases.compactMap { section in
            guard let tasks = bySection[section] else { return nil }
            return (
                section,
                section == .completed ? tasks.sorted { $0.updatedAt > $1.updatedAt } : tasks
            )
        }
    }

    var notificationsBlocked: Bool {
        settings.notificationsEnabled && status?.notificationsAllowed == false
    }

    var needsYouCount: Int { tasks.filter { section(of: $0) == .needsYou }.count }

    /// The number on the icon and in the sidebar. A task that is overdue and also needs an answer counts once.
    var waitingCount: Int {
        tasks.filter { $0.isOverdue(at: now) || section(of: $0) == .needsYou }.count
    }

    func recurrence(_ task: RecallTask) -> String? {
        if task.schedule.trigger == .afterTask, let parent = self.task(task.schedule.afterTaskID) {
            return "After \"\(parent.title)\" succeeds"
        }
        return task.schedule.isRecurring ? task.schedule.summary : nil
    }

    /// The one line that says when, or what is happening right now.
    func timing(_ task: RecallTask) -> String {
        if let run = active(task) {
            return run.status == .queued
                ? "Queued"
                : "Running since \((run.startedAt ?? now).formatted(date: .omitted, time: .shortened))"
        }
        if let run = waiting(task), !task.needsApproval {
            return run.askedByClaude
                ? "Claude asked to run it, \(run.scheduledAt.friendly(now: now))"
                : "Ready to run, was due \(run.scheduledAt.friendly(now: now))"
        }
        if task.status == .completed { return "Completed \(task.updatedAt.friendly(now: now))" }
        if task.status == .paused { return "Paused" }
        if let run = retry(task) { return "Trying again \(run.runAfter.friendly(now: now))" }
        if let until = task.snoozedUntil, until > now {
            return "Snoozed until \(until.friendly(now: now))"
        }
        if let since = task.awaitingSince { return "Was due \(since.friendly(now: now))" }
        if let due = task.dueAt {
            return due < now ? "Was due \(due.friendly(now: now))" : due.friendly(now: now)
        }
        return task.schedule.kind == .trigger ? "Waiting for its trigger" : "No next run"
    }

    // MARK: Changing

    /// Every change goes through here: off the main thread, with any error shown to the user. The store then signals the reload.
    func perform(_ action: @escaping @Sendable (Store) throws -> Void) {
        guard let store else { return }
        Task { do { try await Task.detached { try action(store) }.value } catch { show(error) } }
    }

    func complete(_ task: RecallTask, stopRepeating: Bool = false) {
        perform { try $0.complete(task.id, stopRepeating: stopRepeating) }
    }

    func snooze(_ task: RecallTask, until date: Date) {
        perform { try $0.snooze(task.id, until: date, by: .user) }
    }

    func snoozeByDefault(_ task: RecallTask) {
        snooze(task, until: Date().addingTimeInterval(Double(settings.defaultSnoozeMinutes) * 60))
    }

    func togglePause(_ task: RecallTask) {
        perform { _ = task.status == .paused ? try $0.resume(task.id) : try $0.pause(task.id) }
    }

    func runNow(_ taskID: String) { perform { try $0.runNow(taskID, by: .user) } }

    func skip(_ execution: Execution) { perform { try $0.skip(execution.id) } }

    func duplicate(_ task: RecallTask) {
        guard let store else { return }
        Task {
            do {
                selection = try await Task.detached { try store.duplicate(task.id) }.value.id
            } catch { show(error) }
        }
    }

    func delete(_ task: RecallTask) {
        guard
            confirm(
                "Delete \"\(task.title)\"?",
                "Its schedule is removed and any run in progress is stopped. Its run history stays until it expires. This cannot be undone.",
                button: "Delete")
        else { return }
        if selection == task.id { selection = nil }
        perform { try $0.delete(task.id) }
    }

    func setSchedulerPaused(_ paused: Bool) { change { $0.schedulerPaused = paused } }

    func change(_ edit: @escaping @Sendable (inout AppSettings) -> Void) {
        edit(&settings)
        perform { try $0.updateSettings(edit) }
    }

    func setting<Value: Sendable>(_ path: WritableKeyPath<AppSettings, Value> & Sendable)
        -> Binding<Value>
    {
        Binding {
            self.settings[keyPath: path]
        } set: { value in
            self.change { $0[keyPath: path] = value }
        }
    }

    // MARK: Windows, sheets and alerts

    /// Opens the main window with a sheet on it. Returns false when another sheet is open, so nothing half-written is lost.
    @discardableResult
    func present(_ sheet: Sheet) -> Bool {
        openMainWindow()
        guard self.sheet == nil, store != nil else {
            NSSound.beep()
            return false
        }
        self.sheet = sheet
        return true
    }

    func newTask() {
        present(
            .editor(
                EditorRequest(
                    task: RecallTask(title: "", schedule: .once(.nextFullHour)), isNew: true)))
    }

    func reveal(_ taskID: String) {
        search = ""
        matches = nil
        selection = taskID
        sidebar =
            task(taskID).map { [.completed, .paused].contains(section(of: $0)) } == true
            ? .all : .activity
        openMainWindow()
    }

    /// `recall://task/<id>` and `recall://open`. Links only navigate, they never change anything.
    func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "recall" else { return }
        if url.host() == "task", url.pathComponents.count == 2 {
            reveal(url.pathComponents[1])
        } else {
            openMainWindow()
        }
    }

    func show(_ error: Error, title: String = "That did not work") {
        // From the run loop rather than this task, so the rest of the app keeps updating behind the alert.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = error.localizedDescription
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    func confirm(_ title: String, _ message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let action = alert.addButton(withTitle: button)
        action.hasDestructiveAction = true
        // Not the default button, so a stray Return cannot confirm something that cannot be undone.
        action.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}
