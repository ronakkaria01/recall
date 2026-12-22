import RecallCore
import SwiftUI

/// Exactly what a task will run, in full: nothing is shortened, and characters that could mislead are escaped.
struct ActionDetails: View {
    let task: RecallTask
    let settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch task.action {
            case .reminder: Text("Shows a notification. Nothing is run.")
            case .command(let action): command(action)
            case .script(let action): script(action)
            case .ai(let action): ai(action)
            case .openApp(let action): Field("Opens the app", action.app)
            case .openURL(let action): Field("Opens the address", action.url)
            case .file(let action):
                Field(action.operation.label, action.path)
                if let destination = action.destination {
                    Field(
                        action.operation.needsDestination ? "To" : "Destination (not used)",
                        destination)
                }
            }
            if !task.action.environment.isEmpty {
                EnvironmentList(taskID: task.id, variables: task.action.environment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func command(_ action: CommandAction) -> some View {
        if let command = action.shellCommand {
            Field("Runs in a shell, \(action.shell) -c", command, role: .code)
        } else {
            ForEach(Array(action.steps.enumerated()), id: \.offset) { index, step in
                Arguments(
                    title: action.steps.count == 1
                        ? "Runs this program directly, without a shell"
                        : "Step \(index + 1) of \(action.steps.count), runs directly without a shell",
                    words: step)
            }
            if action.steps.count > 1 {
                Text("Steps run in order and stop at the first failure.").font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        Field(
            "In folder", action.workingDirectory ?? "\(settings.defaultWorkingDirectory) (default)")
    }

    @ViewBuilder private func script(_ action: ScriptAction) -> some View {
        Field(
            action.interpreter == .executable
                ? "Runs the file itself" : "Runs with \(action.interpreter.rawValue)", action.path)
        if !action.arguments.isEmpty {
            Arguments(title: "Arguments", words: action.arguments, startsWithProgram: false)
        }
        Field(
            "In folder",
            action.workingDirectory
                ?? "\((action.path as NSString).deletingLastPathComponent) (the script's folder)")
        HStack {
            Text(
                "Approval covers the path, not the contents. If the file changes later, the new version runs."
            ).font(.callout).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            Spacer()
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([
                    URL(fileURLWithPath: action.path.expandingTilde)
                ])
            }.controlSize(.small)
        }
    }

    @ViewBuilder private func ai(_ action: AIAction) -> some View {
        Field("Prompt for Claude", action.prompt, role: .prose)
        Field("In folder", action.workingDirectory)
        ForEach(Array(action.additionalDirectories.enumerated()), id: \.offset) {
            Field("Also has access to", $1)
        }
        LabeledContent("Access", value: action.access.label)
        if !action.allowedTools.isEmpty {
            Arguments(
                title: "Allowed tools, used without asking", words: action.allowedTools,
                startsWithProgram: false, noun: "Tool")
        }
        LabeledContent("Web search and pages", value: action.webAccess ? "Allowed" : "Not allowed")
        LabeledContent("Your Recall tasks", value: action.recallAccess ? "Can read" : "No access")
        if let model = action.model {
            Field("Model", model)
        } else {
            LabeledContent("Model", value: "Claude Code's default")
        }
        if let output = action.outputPath {
            Field("Saves the result to, replacing the file", output)
        }
        Text(
            "The prompt and any files Claude reads are sent to Anthropic. The result is kept on this Mac."
        ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A caption with one complete, selectable value under it.
private struct Field: View {
    let label: String, value: String, role: TextRole

    init(_ label: String, _ value: String, role: TextRole = .single) {
        self.label = label
        self.value = value
        self.role = role
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(Visible.text(value, role)).font(role == .prose ? .body : .body.monospaced())
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(
                    maxWidth: .infinity, alignment: .leading
                ).padding(8).greyBox()
            if Visible.hasHidden(value, role) { HiddenWarning() }
        }
    }
}

/// One line per argument, so where one ends and the next begins is never in doubt.
private struct Arguments: View {
    let title: String, words: [String]
    var startsWithProgram = true
    var noun = "Argument"

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    GridRow {
                        Text(
                            startsWithProgram && index == 0
                                ? "Program" : "\(noun) \(startsWithProgram ? index : index + 1)"
                        ).font(.caption).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        if word.isEmpty {
                            Text("empty").italic().foregroundStyle(.secondary)
                        } else {
                            Text(Visible.text(word, .single)).font(.body.monospaced())
                                .textSelection(.enabled).fixedSize(
                                    horizontal: false, vertical: true
                                ).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).greyBox()
            if words.contains(where: { Visible.hasHidden($0, .single) }) { HiddenWarning() }
        }
    }
}

struct HiddenWarning: View {
    var body: some View {
        Label(
            "Contains hidden or unusual characters, marked in red.",
            systemImage: "eye.trianglebadge.exclamationmark"
        ).font(.callout).foregroundStyle(.red)
    }
}

private struct EnvironmentList: View {
    let taskID: String, variables: [EnvironmentVariable]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Environment variables").font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(variables.enumerated()), id: \.offset) { _, variable in
                    if variable.secret {
                        HStack {
                            Text(Visible.text(variable.name, .single)).font(.body.monospaced())
                            SecretState(taskID: taskID, name: variable.name)
                        }
                    } else {
                        Text(Visible.text("\(variable.name)=\(variable.value ?? "")", .single))
                            .font(.body.monospaced()).textSelection(.enabled).fixedSize(
                                horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).greyBox()
        }
    }
}

/// Says whether the Keychain has a value. The value itself is never read.
struct SecretState: View {
    @Environment(AppModel.self) private var model
    let taskID: String, name: String
    @State private var stored: Bool?

    var body: some View {
        Group {
            switch stored {
            case true?:
                Label("Stored in the Keychain", systemImage: "key.fill").foregroundStyle(.secondary)
            case false?: Label("No value stored", systemImage: "key.slash").foregroundStyle(.orange)
            case nil: Text(" ")
            }
        }
        .font(.callout)
        .task(id: "\(name)\(model.revision)") {
            stored = await Task.detached { [taskID, name] in
                Secrets.exists(taskID: taskID, name: name)
            }.value
        }
    }
}
