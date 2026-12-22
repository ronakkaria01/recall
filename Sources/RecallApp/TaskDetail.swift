import RecallCore
import SwiftUI

struct TaskDetail: View {
    @Environment(AppModel.self) private var model
    let task: RecallTask
    @State private var executions: [Execution] = []
    @State private var snoozes: [SnoozeRecord] = []
    @State private var version = 0

    var body: some View {
        Form {
            Section {
                header
                if task.needsApproval {
                    ApprovalBanner(task: task) { version += 1 }
                } else if let run = model.waiting(task) {
                    ConfirmBanner(execution: run)
                }
                if !task.notes.isEmpty {
                    Text(Visible.text(task.notes, .prose)).textSelection(.enabled).fixedSize(
                        horizontal: false, vertical: true)
                }
            }
            schedule
            if task.type != .reminder, !task.needsApproval {
                Section("What it runs") { ActionDetails(task: task, settings: model.settings) }
            }
            if let last = executions.first(where: { $0.status.isFinished }) {
                Section("Last result") {
                    ExecutionSummary(execution: last)
                    if last.taskType != .reminder, last.startedAt != nil {
                        OutputView(execution: last, fills: false).id(last.id)
                    }
                }
            }
            settings
            Section("Run history") {
                if executions.isEmpty { Text("Not run yet").foregroundStyle(.secondary) }
                ForEach(executions) { ExecutionDisclosure(execution: $0) }
            }
            if !snoozes.isEmpty {
                Section("Snooze history") {
                    ForEach(Array(snoozes.enumerated()), id: \.offset) { _, snooze in
                        LabeledContent(
                            "\(snooze.snoozedBy.label), \(snooze.snoozedAt.friendly(now: model.now))",
                            value: "Until \(snooze.snoozedUntil.friendly(now: model.now))")
                    }
                }
            }
            Section("About") {
                if let category = task.category { LabeledContent("Category", value: category) }
                if !task.tags.isEmpty {
                    LabeledContent("Tags", value: task.tags.joined(separator: ", "))
                }
                LabeledContent(
                    "Added by",
                    value: "\(task.createdBy.label), \(task.createdAt.friendly(now: model.now))")
                LabeledContent("Last changed", value: task.updatedAt.friendly(now: model.now))
            }
        }
        .formStyle(.grouped)
        .id(version)
        .task(id: model.revision) {
            guard let store = model.store else { return }
            let id = task.id
            guard
                let loaded = try? await Task.detached(operation: {
                    (
                        try store.executions(taskID: id, limit: 30),
                        try store.snoozeHistory(taskID: id)
                    )
                }).value
            else { return }
            (executions, snoozes) = loaded
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: task.type.symbol).foregroundStyle(.secondary).accessibilityLabel(
                    task.type.label)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(model.timing(task)).foregroundStyle(
                        task.isOverdue(at: model.now)
                            ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
            }
            HStack {
                if let run = model.active(task) {
                    Button("Stop") { model.perform { try $0.cancel(run.id) } }.disabled(
                        run.cancelRequested)
                } else if task.type != .reminder, !task.needsApproval, model.waiting(task) == nil {
                    Button("Run now") { model.runNow(task.id) }
                }
                if task.status == .paused { Button("Resume") { model.togglePause(task) } }
                if task.status == .active {
                    Button("Complete") { model.complete(task) }
                    Menu("Snooze") {
                        SnoozeItems(model: model, task: task)
                    } primaryAction: {
                        model.snoozeByDefault(task)
                    }.fixedSize()
                }
                Button("Edit…") { model.present(.editor(EditorRequest(task: task, isNew: false))) }
                Spacer()
                Menu("More actions", systemImage: "ellipsis.circle") {
                    TaskActions(model: model, task: task)
                }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize().help("More actions")
            }
        }
        .padding(.vertical, 2)
    }

    private var schedule: some View {
        Section("Schedule") {
            LabeledContent("When", value: model.recurrence(task) ?? task.schedule.summary)
            if task.status == .active, let next = task.nextRunAt {
                LabeledContent("Next run", value: next.friendly(now: model.now))
            }
            if let until = task.snoozedUntil {
                LabeledContent("Snoozed until", value: until.friendly(now: model.now))
            }
            if let followUp = task.followUpAt {
                LabeledContent("Next follow-up", value: followUp.friendly(now: model.now))
            }
            if let path = task.schedule.path, task.schedule.kind == .trigger {
                LabeledContent("Watches") { PathText(path: path) }
            }
            if let end = task.schedule.endAt {
                LabeledContent("Ends", value: end.friendly(now: model.now))
            }
            if task.schedule.timeZone != TimeZone.current.identifier {
                LabeledContent("Time zone", value: task.schedule.timeZone)
            }
            if let condition = task.condition {
                LabeledContent(
                    condition.kind == .exists
                        ? "Only if this exists" : "Only if this does not exist"
                ) { PathText(path: condition.path) }
            }
        }
    }

    private var settings: some View {
        Section("Settings") {
            if task.type == .reminder {
                LabeledContent("Notification", value: task.options.notify ? "On" : "Off")
                if let minutes = task.options.followUpMinutes {
                    LabeledContent(
                        "Repeats until completed",
                        value: "Every \(durationText(Double(minutes) * 60))")
                }
            } else {
                LabeledContent(
                    "Before each run",
                    value: task.options.confirmEachRun ? "Asks you" : "Runs without asking")
                LabeledContent(
                    "Time limit", value: durationText(Double(task.options.timeoutSeconds)))
                LabeledContent(
                    "Retries",
                    value: task.options.maxRetries == 0
                        ? "None"
                        : "\(task.options.maxRetries), first after \(durationText(Double(task.options.retryDelaySeconds)))"
                )
                LabeledContent("Notifications", value: notifications)
            }
            LabeledContent("If missed", value: task.options.missedLabel)
        }
    }

    private var notifications: String {
        guard task.options.notify else { return "Off" }
        switch (task.options.notifyOnSuccess, task.options.notifyOnFailure) {
        case (true, true): return "When it finishes or fails"
        case (true, false): return "When it finishes"
        case (false, true): return "When it fails"
        case (false, false): return "Only when it needs you"
        }
    }
}

struct PathText: View {
    let path: String
    var body: some View {
        Text(Visible.text(path, .single)).font(.body.monospaced()).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
