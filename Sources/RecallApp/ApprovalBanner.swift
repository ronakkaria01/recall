import RecallCore
import SwiftUI

/// The security boundary: Claude can add tasks, only a person clicking here lets them run.
struct ApprovalBanner: View {
    @Environment(AppModel.self) private var model
    let task: RecallTask
    /// Starts the page again from the top, so a new version is read from its beginning.
    let showNewVersion: () -> Void
    /// Only in the popup, which can be put off. On a task's own page there is nothing to put off.
    var later: (() -> Void)?
    /// The popup appears by itself, so for a moment its buttons ignore clicks that were meant for whatever was there before.
    @State private var ready: Bool
    /// What the user is reading. It never changes while the banner is up, so nothing can be swapped in under the pointer, and its hash is what gets approved.
    @State private var shown: RecallTask

    init(task: RecallTask, later: (() -> Void)? = nil, showNewVersion: @escaping () -> Void) {
        self.task = task
        self.later = later
        self.showNewVersion = showNewVersion
        _ready = State(initialValue: later == nil)
        _shown = State(initialValue: task)
    }

    private var changed: Bool {
        task.approvalHash != shown.approvalHash || task.title != shown.title
            || task.schedule != shown.schedule || task.condition != shown.condition
            || task.options != shown.options
    }

    /// In the popup, a run that is already due. Approving there also answers that question, instead of asking a second one straight after.
    private var due: Execution? { later == nil ? nil : model.waiting(task) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check this before it can run").font(.headline)
                    Text(
                        "\(shown.actionBy == .claude ? "Claude wrote this." : "You wrote this.") It will not run until you approve it."
                    ).font(.callout).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                }
            }
            ActionDetails(task: shown, settings: model.settings)
            Divider()
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                row("When", when)
                row("", "Claude can change when this runs without asking you again.")
                if let path = shown.schedule.path, shown.schedule.kind == .trigger {
                    row("Watches", path)
                }
                if let condition = shown.condition {
                    row(
                        "Only if",
                        "\(condition.path) \(condition.kind == .exists ? "exists" : "does not exist")"
                    )
                }
                row(
                    "Each time",
                    shown.options.confirmEachRun
                        ? "Asks you before every run" : "Runs without asking again")
                row("If missed", shown.options.missedLabel)
                row(
                    "Limits",
                    "Stopped after \(durationText(Double(shown.options.timeoutSeconds))), \(shown.options.maxRetries == 0 ? "no retries" : "up to \(shown.options.maxRetries) \(shown.options.maxRetries == 1 ? "retry" : "retries")")"
                )
            }
            .font(.callout)
            // Last, so everything above has been on screen before the button is.
            Text(
                shown.rejectingDeletes
                    ? "Reject deletes this task."
                    : "Reject pauses this task. It cannot run until you approve it."
            ).font(.callout).foregroundStyle(.secondary)
            HStack {
                if let later { Button("Decide later", action: later) }
                if changed {
                    Label(
                        "This task changed while you were reading it.",
                        systemImage: "arrow.triangle.2.circlepath"
                    ).foregroundStyle(.red)
                    Spacer()
                    Button("Show the new version", action: showNewVersion)
                } else {
                    Spacer()
                    // The popup floats above other windows, so it steps aside for the editor and asks again about the saved version.
                    Button("Edit…") {
                        later?()
                        model.present(.editor(EditorRequest(task: task, isNew: false)))
                    }
                    Button("Reject", role: .destructive) { [shown] in
                        model.perform { try $0.reject(shown.id, expectedHash: shown.approvalHash) }
                    }.disabled(!ready)
                    Button(due == nil ? "Approve" : "Approve and run now") { [shown, due] in
                        model.perform {
                            try $0.approve(shown.id, expectedHash: shown.approvalHash)
                            if let due { try $0.confirm(due.id) }
                        }
                    }
                    .buttonStyle(.borderedProminent).disabled(!ready)
                }
            }
        }
        .questionBox()
        .task(id: due?.id) {
            guard later != nil else { return }
            ready = false
            try? await Task.sleep(for: .seconds(1))
            ready = !Task.isCancelled
        }
    }

    /// macOS puts a narrow no-break space in times, which must not be reported as a hidden character.
    private var when: String {
        ((model.recurrence(shown) ?? shown.schedule.summary)
            + (shown.schedule.isRecurring
                ? shown.nextRunAt.map { ", next \($0.friendly(now: model.now))" } ?? "" : ""))
            .replacing("\u{202F}", with: " ")
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(Visible.text(value, .single)).textSelection(.enabled).fixedSize(
                horizontal: false, vertical: true
            ).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// An approved task that asks before each run, that was missed, or that Claude would like to run.
struct ConfirmBanner: View {
    @Environment(AppModel.self) private var model
    let execution: Execution

    var body: some View {
        HStack {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Run this now?").font(.headline)
                Text(
                    execution.askedByClaude
                        ? "Claude asked for this run, \(execution.scheduledAt.friendly(now: model.now))."
                        : "It was due \(execution.scheduledAt.friendly(now: model.now))."
                ).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Skip") { model.skip(execution) }
            Button("Run") { model.perform { [execution] in try $0.confirm(execution.id) } }
                .buttonStyle(.borderedProminent)
        }
        .questionBox()
    }
}
