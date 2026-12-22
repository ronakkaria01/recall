import RecallCore
import SwiftUI

/// The actions for one task, shared by the Task menu, the context menu and the detail pane.
struct TaskActions: View {
    let model: AppModel
    let task: RecallTask
    /// Only the menu bar claims the shortcuts, so each one fires once.
    var shortcuts = false

    var body: some View {
        if task.status != .completed {
            Button("Complete", systemImage: "checkmark.circle") { model.complete(task) }
                .keyboardShortcut(shortcut(.return))
            if task.schedule.isRecurring {
                Button("Complete and stop repeating", systemImage: "checkmark.circle.badge.xmark") {
                    model.complete(task, stopRepeating: true)
                }.keyboardShortcut(shortcut(.return, [.command, .shift]))
            }
        }
        Menu("Snooze", systemImage: "clock") {
            SnoozeItems(model: model, task: task, shortcuts: shortcuts)
        }.disabled(task.status == .paused)
        Divider()
        Button("Reschedule…", systemImage: "calendar") { model.present(.reschedule(task)) }
            .keyboardShortcut(shortcut("r", [.command, .shift]))
        Button("Edit…", systemImage: "pencil") {
            model.present(.editor(EditorRequest(task: task, isNew: false)))
        }.keyboardShortcut(shortcut("e"))
        Button("Run now", systemImage: "play") { model.runNow(task.id) }.keyboardShortcut(
            shortcut("r")
        ).disabled(task.needsApproval || model.active(task) != nil)
        if task.status != .completed {
            Button(
                task.status == .paused ? "Resume" : "Pause",
                systemImage: task.status == .paused ? "play.circle" : "pause.circle"
            ) { model.togglePause(task) }.keyboardShortcut(shortcut("p", [.command, .shift]))
        }
        Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicate(task) }
            .keyboardShortcut(shortcut("d"))
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { model.delete(task) }
    }

    private func shortcut(_ key: KeyEquivalent, _ modifiers: EventModifiers = .command)
        -> KeyboardShortcut?
    { shortcuts ? KeyboardShortcut(key, modifiers: modifiers) : nil }
}

struct SnoozeItems: View {
    let model: AppModel
    let task: RecallTask
    var shortcuts = false

    var body: some View {
        Button("For \(durationText(Double(model.settings.defaultSnoozeMinutes) * 60)) (default)") {
            model.snoozeByDefault(task)
        }.keyboardShortcut(shortcuts ? KeyboardShortcut("s", modifiers: [.command, .shift]) : nil)
        Divider()
        ForEach(Snooze.allCases, id: \.self) { snooze in
            Button(snooze.label) { model.snooze(task, until: snooze.date()) }
        }
        Divider()
        Button("Custom date and time…") { model.present(.snooze(task)) }
    }
}

struct SnoozeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: RecallTask
    @State private var date = Snooze.tomorrow.date()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Snooze \"\(task.title)\"").font(.headline).lineLimit(2)
            DatePicker("Until", selection: $date, in: Date()...)
            Text(
                task.schedule.isRecurring
                    ? "Its repeating schedule does not change." : "Its schedule does not change."
            ).font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Snooze") {
                    model.snooze(task, until: date)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

struct RescheduleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: RecallTask
    @State private var schedule: Schedule
    @State private var error: String?

    init(task: RecallTask) {
        self.task = task
        _schedule = State(initialValue: task.schedule)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Reschedule \"\(task.title)\"") {
                    ScheduleEditor(schedule: $schedule, taskID: task.id)
                }
            }.formStyle(.grouped)
            SheetFooter(error: error, action: "Save", disabled: false) {
                guard let store = model.store else { return }
                let schedule = schedule.tidied(from: task.schedule)
                Task {
                    do {
                        _ = try await Task.detached { [task] in
                            try store.update(task.id, by: .user, expecting: task.approvalHash) {
                                $0.schedule = schedule
                            }
                        }.value
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
        .frame(width: 520, height: 460)
    }
}

/// The bottom bar of an editing sheet: what is wrong on the left, Cancel and the main button on the right.
struct SheetFooter: View {
    @Environment(\.dismiss) private var dismiss
    let error: String?
    let action: String
    let disabled: Bool
    let perform: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) {
                    // A number field only hands over its value when it loses focus, which clicking a button does not do.
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    DispatchQueue.main.async(execute: perform)
                }
                .keyboardShortcut(.defaultAction).disabled(disabled)
            }
            .padding(14)
        }
        .background(.bar)
    }
}
