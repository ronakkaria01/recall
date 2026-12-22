import RecallCore
import SwiftUI

/// One line of text in, a prefilled editor out. Nothing is saved until the user saves it there.
struct QuickCapture: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var model = model
        let isEmpty = model.captureText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 6) {
            TextField("Remind me to…", text: $model.captureText).textFieldStyle(.roundedBorder)
                .focused($focused).onSubmit { if !isEmpty { model.draftWithClaude() } }.disabled(
                    model.isDrafting)
            HStack(spacing: 8) {
                if model.isDrafting {
                    ProgressView().controlSize(.small)
                    Text("Claude is reading that…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancelDraft() }
                } else {
                    Text("Return asks Claude to draft it").foregroundStyle(.secondary)
                    Spacer()
                    Button("Add as reminder") { model.draftLocally() }.disabled(isEmpty)
                        .keyboardShortcut("l").help(
                            "Finds a date in the text without using Claude (⌘L)")
                }
            }
            .font(.caption).controlSize(.small)
        }
        .onAppear { focused = true }
    }
}

extension AppModel {
    var isDrafting: Bool { drafting != nil }

    /// Belongs to the model, not the view, so closing the menu bar panel does not throw the request away.
    func draftWithClaude() {
        let text = captureText
        let settings = settings
        drafting = Task {
            do {
                var (task, missing) = try await ClaudeCodeProvider().draft(
                    from: text, settings: settings)
                guard !Task.isCancelled else { return }
                let followUp = task.options.followUpMinutes
                task.options = .defaults(for: task.type, settings: settings)
                task.options.followUpMinutes = followUp
                review(
                    task, note: "Drafted by Claude from \"\(text)\". Check it before you save.",
                    warning: missing)
            } catch {
                guard !Task.isCancelled else { return }
                review(
                    Self.localDraft(from: text),
                    note:
                        "Claude could not help, so Recall looked for a date itself. \(error.localizedDescription)"
                )
            }
        }
    }

    func draftLocally() { review(Self.localDraft(from: captureText), note: nil) }

    /// The offline path. Without a time in the text it suggests the next full hour, which the user sees in the editor.
    private static func localDraft(from text: String) -> RecallTask {
        let (title, date) = PlainText.reminder(from: text)
        return RecallTask(
            title: title.isEmpty ? text : title, schedule: .once(date ?? Date.nextFullHour))
    }

    func cancelDraft() {
        drafting?.cancel()
        drafting = nil
    }

    private func review(_ task: RecallTask, note: String?, warning: String? = nil) {
        drafting = nil
        if case .capture = sheet { sheet = nil }
        if present(.editor(EditorRequest(task: task, isNew: true, note: note, warning: warning))) {
            captureText = ""
        }
    }
}

struct QuickCaptureSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quick capture").font(.headline)
            QuickCapture()
            HStack {
                Text("You review the task before it is saved.").font(.callout).foregroundStyle(
                    .secondary)
                Spacer()
                Button("Close", role: .cancel) {
                    model.cancelDraft()
                    model.sheet = nil
                }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
