import Foundation
import RecallCore

/// The editor's working copy. It keeps a value for every type, so trying another type and coming back loses nothing.
struct TaskDraft: Sendable {
    struct Step: Identifiable, Sendable {
        let id = UUID()
        var program = ""
        var arguments: [Word] = []
    }

    struct Variable: Identifiable, Sendable {
        let id = UUID()
        var name = ""
        /// For a secret, only what was typed just now. A stored value is never read back.
        var value = ""
        var secret = false
    }

    let original: RecallTask
    var title: String, notes: String, category: String, tags: String
    var type: TaskType
    var usesShell = false, shell = "/bin/zsh", shellCommand = "", steps = [Step()]
    var scriptPath = "", interpreter = Interpreter.executable, scriptArguments: [Word] = []
    var workingDirectory = "", variables: [Variable] = []
    var ai: AIAction, folders: [Word] = [], tools: [Word] = []
    var app = "", url = "", file = FileAction(operation: .copy, path: "")
    var schedule: Schedule
    var condition: FileCondition?
    var options: TaskOptions

    init(_ task: RecallTask, settings: AppSettings) {
        original = task
        title = task.title
        notes = task.notes
        category = task.category ?? ""
        tags = task.tags.joined(separator: ", ")
        type = task.type
        // The whole home folder is too much to hand to Claude by default, so the user picks one.
        ai = AIAction(
            prompt: "",
            workingDirectory: settings.defaultWorkingDirectory == "~"
                ? "" : settings.defaultWorkingDirectory)
        schedule = task.schedule
        condition = task.condition
        options = task.options
        variables = task.action.environment.map {
            Variable(name: $0.name, value: $0.value ?? "", secret: $0.secret)
        }
        switch task.action {
        case .reminder: break
        case .command(let action):
            usesShell = action.shellCommand != nil
            shell = action.shell
            shellCommand = action.shellCommand ?? ""
            if !action.steps.isEmpty {
                steps = action.steps.map {
                    Step(program: $0.first ?? "", arguments: $0.dropFirst().map { Word(text: $0) })
                }
            }
            workingDirectory = action.workingDirectory ?? ""
        case .script(let action):
            scriptPath = action.path
            interpreter = action.interpreter
            scriptArguments = action.arguments.map { Word(text: $0) }
            workingDirectory = action.workingDirectory ?? ""
        case .ai(let action):
            ai = action
            folders = action.additionalDirectories.map { Word(text: $0) }
            tools = action.allowedTools.map { Word(text: $0) }
        case .openApp(let action): app = action.app
        case .openURL(let action): url = action.url
        case .file(let action): file = action
        }
    }

    /// Built only from what the form shows for the current type.
    var action: Action {
        let environment = variables.map {
            EnvironmentVariable(name: $0.name, value: $0.secret ? nil : $0.value, secret: $0.secret)
        }
        let directory = workingDirectory.isEmpty ? nil : workingDirectory
        switch type {
        case .reminder: return .reminder
        case .command:
            return .command(
                CommandAction(
                    steps: usesShell ? [] : steps.map { [$0.program] + $0.arguments.map(\.text) },
                    shellCommand: usesShell ? shellCommand : nil, shell: shell,
                    workingDirectory: directory, environment: environment))
        case .script:
            return .script(
                ScriptAction(
                    path: scriptPath, interpreter: interpreter,
                    arguments: scriptArguments.map(\.text), workingDirectory: directory,
                    environment: environment))
        case .ai:
            var action = ai
            action.additionalDirectories = folders.map(\.text).filter { !$0.isEmpty }
            action.allowedTools =
                action.access == .custom ? tools.map(\.text).filter { !$0.isEmpty } : []
            return .ai(action)
        case .openApp: return .openApp(OpenAppAction(app: app))
        case .openURL: return .openURL(OpenURLAction(url: url))
        case .file:
            return .file(
                FileAction(
                    operation: file.operation, path: file.path,
                    destination: file.operation.needsDestination ? file.destination : nil))
        }
    }

    func apply(to task: inout RecallTask) {
        task.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        task.notes = notes
        task.category = category.isEmpty ? nil : category
        task.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        task.action = action
        task.schedule = schedule.tidied(from: original.schedule)
        task.condition = condition
        task.options = options
        if type != .reminder { task.options.followUpMinutes = nil }
    }

    var task: RecallTask {
        var task = original
        apply(to: &task)
        return task
    }

    var newSecrets: [(name: String, value: String)] {
        type == .command || type == .script
            ? variables.filter { $0.secret && !$0.value.isEmpty }.map { ($0.name, $0.value) } : []
    }
}
