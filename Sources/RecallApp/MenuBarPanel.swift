import RecallCore
import SwiftUI

struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel

    var body: some View {
        // Approvals and questions count too: with notifications off, this number is the only sign of them.
        let waiting = model.waitingCount
        let state = SchedulerState(model.status)
        HStack(spacing: 3) {
            Image(systemName: state == .running || model.status == nil ? "bell" : state.symbol)
            if waiting > 0 { Text("\(waiting)") }
        }
        .accessibilityLabel(
            "Recall, \(waiting) waiting for you, scheduler \(state.label.lowercased())"
        )
        // The label exists for as long as the app does, which makes it the one place that can always open the window.
        .onAppear {
            model.openMainWindow = {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "main")
                NSApp.activate()
            }
        }
    }
}

enum SchedulerState {
    case running, paused, stopped

    init(_ status: SchedulerStatus?) {
        self = status?.running != true ? .stopped : status?.paused == true ? .paused : .running
    }

    var label: String {
        switch self {
        case .running: "Running"
        case .paused: "Paused"
        case .stopped: "Not running"
        }
    }

    var symbol: String {
        switch self {
        case .running: "checkmark.circle.fill"
        case .paused: "pause.circle.fill"
        case .stopped: "exclamationmark.triangle.fill"
        }
    }

    var colour: Color {
        switch self {
        case .running: .green
        case .paused: .orange
        case .stopped: .red
        }
    }
}

struct PauseSchedulerButton: View {
    let model: AppModel

    var body: some View {
        let paused = model.settings.schedulerPaused
        let title = paused ? "Resume scheduler" : "Pause scheduler"
        Button(title, systemImage: paused ? "play.fill" : "pause.fill") {
            model.setSchedulerPaused(!paused)
        }.help(title)
    }
}

/// Shown wherever the user would otherwise wait for a banner that never comes.
struct NotificationsOffNotice: View {
    static func openSettings() {
        if let url = URL(
            string:
                "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(RunnerAgent.label)"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Label("Notifications are off", systemImage: "bell.slash.fill").foregroundStyle(.orange)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Turn on…", action: Self.openSettings).controlSize(.small).help(
                "Opens System Settings. Turn on Allow notifications for Recall.")
        }
        .font(.callout)
    }
}

struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @State private var selection: String?
    @FocusState private var listFocused: Bool

    /// Overdue first, then what needs an answer, then what is happening and what comes next.
    private var feed: [(section: TaskSection, tasks: [RecallTask])] {
        let groups = Dictionary(
            uniqueKeysWithValues: model.groups(for: .activity).map { ($0.section, $0.tasks) })
        return [.overdue, .needsYou, .running, .today, .upcoming].compactMap { section in
            groups[section].map { (section, section == .upcoming ? Array($0.prefix(4)) : $0) }
        }
    }

    var body: some View {
        let feed = feed
        VStack(spacing: 0) {
            header.padding(.horizontal, 14).padding(.vertical, 10)
            QuickCapture().padding(.horizontal, 14).padding(.bottom, 10)
            if model.notificationsBlocked {
                NotificationsOffNotice().padding(.horizontal, 14).padding(.bottom, 10)
            }
            Divider()
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            } else if feed.isEmpty {
                Text("Nothing waiting").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                list(feed)
            }
            Divider()
            footer.padding(.horizontal, 10).padding(.vertical, 8)
        }
        .frame(width: 360)
    }

    private var header: some View {
        let state = SchedulerState(model.status)
        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(
                    "\(model.status?.overdue ?? 0) overdue, \(model.status?.dueToday ?? 0) due today"
                ).font(.headline)
                if state != .running, model.status != nil {
                    Label("Scheduler \(state.label.lowercased())", systemImage: state.symbol).font(
                        .caption
                    ).foregroundStyle(state.colour)
                }
            }
            Spacer()
            PauseSchedulerButton(model: model).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private func list(_ feed: [(section: TaskSection, tasks: [RecallTask])]) -> some View {
        let rows = feed.reduce(0) { $0 + $1.tasks.count }
        return List(selection: $selection) {
            ForEach(feed, id: \.section) { group in
                Section(group.section.rawValue) { ForEach(group.tasks) { PanelRow(task: $0) } }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .focused($listFocused)
        .contextMenu(forSelectionType: String.self) { ids in
            if let task = model.task(ids.first) { TaskActions(model: model, task: task) }
        } primaryAction: { ids in
            if let id = ids.first { model.reveal(id) }
        }
        .onKeyPress(.return) {
            selection.map {
                model.reveal($0)
                return .handled
            } ?? .ignored
        }
        .onKeyPress("d") {
            model.task(selection).map {
                model.complete($0)
                return .handled
            } ?? .ignored
        }
        .onKeyPress("s") {
            model.task(selection).map {
                model.snoozeByDefault($0)
                return .handled
            } ?? .ignored
        }
        .frame(height: min(CGFloat(rows) * 42 + CGFloat(feed.count) * 28 + 10, 420))
    }

    private var footer: some View {
        HStack(spacing: 2) {
            Button("Open Recall") { model.openMainWindow() }.keyboardShortcut("o")
            Spacer()
            Button("Settings…") {
                NSApp.setActivationPolicy(.regular)
                openSettings()
                NSApp.activate()
            }.keyboardShortcut(",")
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q").help(
                "Closes this app. The scheduler keeps running in the background.")
        }
        .buttonStyle(.accessoryBar)
    }
}

private struct PanelRow: View {
    @Environment(AppModel.self) private var model
    let task: RecallTask

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: task.type.symbol).foregroundStyle(.secondary).frame(width: 18)
                .accessibilityLabel(task.type.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title).lineLimit(1)
                Text(model.timing(task)).font(.caption).rowColour(
                    task.isOverdue(at: model.now) ? .red : .secondary
                ).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let run = model.active(task) {
                Button("Stop") { model.perform { try $0.cancel(run.id) } }
            } else if task.needsApproval {
                Button("Review") { model.reveal(task.id) }
            } else if let run = model.waiting(task) {
                Button("Run") { model.perform { try $0.confirm(run.id) } }
                Button("Skip") { model.skip(run) }
            } else {
                Group {
                    Button("Complete", systemImage: "checkmark.circle") { model.complete(task) }
                        .help("Complete (D)")
                    Menu("Snooze", systemImage: "clock") { SnoozeItems(model: model, task: task) }
                        .menuIndicator(.hidden).fixedSize().help("Snooze (S for the default)")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).menuStyle(.borderlessButton)
                .controlSize(.regular).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.vertical, 1)
    }
}
