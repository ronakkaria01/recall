import CryptoKit
import Foundation

public enum RecallError: LocalizedError, Equatable, Sendable {
    case invalid(String)
    case notFound(String)
    case needsApproval(String)
    case conflict(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message), .conflict(let message): message
        case .notFound(let id): "Nothing found with id \(id)."
        case .needsApproval(let title):
            "'\(title)' has not been approved yet. Open it in the Recall app, check what it will run, and click Approve."
        }
    }
}

public enum TaskType: String, Codable, CaseIterable, Sendable {
    case reminder, command, script, ai, openApp, openURL, file
}

public enum TaskStatus: String, Codable, CaseIterable, Sendable {
    case active, paused, completed
}

/// Who made a change. Anything Claude creates or edits that can run code waits for the user's approval.
public enum Actor: String, Codable, Sendable {
    case user, claude
}

public enum ExecutionStatus: String, Codable, CaseIterable, Sendable {
    case queued, awaitingConfirmation, running, succeeded, failed, timedOut, cancelled, interrupted,
        skipped, missed

    public var isFinished: Bool { ![.queued, .awaitingConfirmation, .running].contains(self) }
    public var isFailure: Bool { [.failed, .timedOut, .interrupted].contains(self) }
}

public enum MissedPolicy: String, Codable, CaseIterable, Sendable {
    case run, skip, notify, ask, withinWindow
}

public struct EnvironmentVariable: Codable, Equatable, Hashable, Sendable {
    public var name: String
    /// Nil for secrets, whose values live only in the Keychain.
    public var value: String?
    public var secret: Bool

    public init(name: String, value: String? = nil, secret: Bool = false) {
        self.name = name
        self.value = value
        self.secret = secret
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        value = try c.decodeIfPresent(String.self, forKey: .value)
        secret = try c.decodeIfPresent(Bool.self, forKey: .secret) ?? false
    }
}

public struct CommandAction: Codable, Equatable, Sendable {
    /// Each step is an executable followed by its arguments. Steps run in order and stop at the first failure. No shell is involved.
    public var steps: [[String]]
    /// Explicit shell mode: the text is handed to `shell -c`. Mutually exclusive with `steps`.
    public var shellCommand: String?
    public var shell: String
    public var workingDirectory: String?
    public var environment: [EnvironmentVariable]

    public init(
        steps: [[String]] = [], shellCommand: String? = nil, shell: String = "/bin/zsh",
        workingDirectory: String? = nil, environment: [EnvironmentVariable] = []
    ) {
        self.steps = steps
        self.shellCommand = shellCommand
        self.shell = shell
        self.workingDirectory = workingDirectory
        self.environment = environment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        steps = try c.decodeIfPresent([[String]].self, forKey: .steps) ?? []
        shellCommand = try c.decodeIfPresent(String.self, forKey: .shellCommand)
        shell = try c.decodeIfPresent(String.self, forKey: .shell) ?? "/bin/zsh"
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        environment = try c.decodeIfPresent([EnvironmentVariable].self, forKey: .environment) ?? []
    }
}

public enum Interpreter: String, Codable, CaseIterable, Sendable {
    case executable, bash, zsh, python3, node
}

public struct ScriptAction: Codable, Equatable, Sendable {
    public var path: String
    public var interpreter: Interpreter
    public var arguments: [String]
    public var workingDirectory: String?
    public var environment: [EnvironmentVariable]

    public init(
        path: String, interpreter: Interpreter? = nil, arguments: [String] = [],
        workingDirectory: String? = nil, environment: [EnvironmentVariable] = []
    ) {
        self.path = path
        self.interpreter = interpreter ?? Self.guess(path)
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        interpreter =
            try c.decodeIfPresent(Interpreter.self, forKey: .interpreter) ?? Self.guess(path)
        arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        environment = try c.decodeIfPresent([EnvironmentVariable].self, forKey: .environment) ?? []
    }

    public static func guess(_ path: String) -> Interpreter {
        switch (path as NSString).pathExtension.lowercased() {
        case "sh", "bash": .bash
        case "zsh": .zsh
        case "py": .python3
        case "js", "mjs", "cjs": .node
        default: .executable
        }
    }
}

/// What a scheduled Claude run may do. There is deliberately no "everything" level.
public enum AIAccess: String, Codable, CaseIterable, Sendable {
    /// Read, search and list files in the allowed folders.
    case readOnly
    /// Also create and edit files in the allowed folders.
    case editFiles
    /// Only the tools named in `allowedTools`, for example `Bash(git status)`.
    case custom
}

public struct AIAction: Codable, Equatable, Sendable {
    public var prompt: String
    public var workingDirectory: String
    public var additionalDirectories: [String]
    public var access: AIAccess
    public var allowedTools: [String]
    public var webAccess: Bool
    /// Gives Claude read-only access to Recall's own tasks, for prompts such as "summarise my pending tasks".
    public var recallAccess: Bool
    public var model: String?
    /// Optional file that receives a copy of the result.
    public var outputPath: String?

    public init(
        prompt: String, workingDirectory: String, additionalDirectories: [String] = [],
        access: AIAccess = .readOnly, allowedTools: [String] = [], webAccess: Bool = false,
        recallAccess: Bool = false, model: String? = nil, outputPath: String? = nil
    ) {
        self.prompt = prompt
        self.workingDirectory = workingDirectory
        self.additionalDirectories = additionalDirectories
        self.access = access
        self.allowedTools = allowedTools
        self.webAccess = webAccess
        self.recallAccess = recallAccess
        self.model = model
        self.outputPath = outputPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        prompt = try c.decode(String.self, forKey: .prompt)
        workingDirectory = try c.decode(String.self, forKey: .workingDirectory)
        additionalDirectories =
            try c.decodeIfPresent([String].self, forKey: .additionalDirectories) ?? []
        access = try c.decodeIfPresent(AIAccess.self, forKey: .access) ?? .readOnly
        allowedTools = try c.decodeIfPresent([String].self, forKey: .allowedTools) ?? []
        webAccess = try c.decodeIfPresent(Bool.self, forKey: .webAccess) ?? false
        recallAccess = try c.decodeIfPresent(Bool.self, forKey: .recallAccess) ?? false
        model = try c.decodeIfPresent(String.self, forKey: .model)
        outputPath = try c.decodeIfPresent(String.self, forKey: .outputPath)
    }
}

extension AIAction {
    public var canWrite: Bool {
        access == .editFiles
            || allowedTools.contains { $0 == "Edit" || $0 == "Write" || $0.hasPrefix("Bash") }
    }

    /// Keeps unattended runs that can change files or reach the web out of places where one bad edit or leak would compromise the Mac. Checked when saving and again when starting, because a link can be repointed in between.
    func validateLocations() throws {
        if canWrite || webAccess {
            for folder in [workingDirectory] + additionalDirectories
            where Self.isSensitive(folder, orContainsHome: true) {
                throw RecallError.invalid(
                    "\(folder) is too broad or too sensitive for a Claude task that can \(canWrite ? "change files" : "use the web"). Choose a project folder instead."
                )
            }
        }
        if let outputPath {
            guard
                ["md", "txt", "json", "csv", "html", "log"].contains(
                    (outputPath as NSString).pathExtension.lowercased()),
                !Self.isSensitive(outputPath, orContainsHome: false)
            else {
                throw RecallError.invalid(
                    "Save the result to a .md, .txt, .json, .csv, .html or .log file outside hidden and Library folders."
                )
            }
        }
    }

    private static func isSensitive(_ path: String, orContainsHome: Bool) -> Bool {
        guard let target = realParts(path), let home = realParts(NSHomeDirectory()) else {
            return true
        }
        if ["/", "system", "volumes", "data"].starts(with: target) { return true }
        if orContainsHome, home.starts(with: target) { return true }
        guard target.starts(with: home) else { return false }
        let inside = target.dropFirst(home.count)
        // iCloud Drive and other cloud folders are ordinary documents that happen to live in Library.
        if inside.first == "library" {
            return !["mobile documents", "cloudstorage"].contains(inside.dropFirst().first)
        }
        return inside.contains { $0.hasPrefix(".") }
    }

    /// Where a path really leads, in lower case because macOS ignores case. The last parts may not exist yet, so links are resolved in the part that does. Nil for a link that leads nowhere.
    private static func realParts(_ path: String) -> [String]? {
        var existing = URL(fileURLWithPath: path.expandingTilde).standardizedFileURL.path
        var missing: [String] = []
        var info = stat()
        while existing != "/", lstat(existing, &info) != 0 {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let resolved = realpath(existing, nil) else { return nil }
        defer { free(resolved) }
        let parts = (URL(fileURLWithPath: String(cString: resolved)).pathComponents + missing).map {
            $0.lowercased()
        }
        // The same files are also visible under the data volume's own mount point.
        return parts.starts(with: ["/", "system", "volumes", "data"])
            ? ["/"] + parts.dropFirst(4) : parts
    }
}

public enum FileOperation: String, Codable, CaseIterable, Sendable {
    case copy, move, trash, createFolder, reveal
}

public struct FileAction: Codable, Equatable, Sendable {
    public var operation: FileOperation
    public var path: String
    public var destination: String?

    public init(operation: FileOperation, path: String, destination: String? = nil) {
        self.operation = operation
        self.path = path
        self.destination = destination
    }
}

public struct OpenAppAction: Codable, Equatable, Sendable {
    /// Path to an .app, bundle identifier, or a name, which becomes a path when the task is saved.
    public var app: String
    public init(app: String) { self.app = app }
}

public struct OpenURLAction: Codable, Equatable, Sendable {
    public var url: String
    public init(url: String) { self.url = url }
}

public enum Action: Equatable, Sendable {
    case reminder
    case command(CommandAction)
    case script(ScriptAction)
    case ai(AIAction)
    case openApp(OpenAppAction)
    case openURL(OpenURLAction)
    case file(FileAction)

    public var type: TaskType {
        switch self {
        case .reminder: .reminder
        case .command: .command
        case .script: .script
        case .ai: .ai
        case .openApp: .openApp
        case .openURL: .openURL
        case .file: .file
        }
    }

    public var environment: [EnvironmentVariable] {
        switch self {
        case .command(let action): action.environment
        case .script(let action): action.environment
        default: []
        }
    }

    /// Exactly what will run, for approval screens and lists.
    public var summary: String {
        switch self {
        case .reminder: return "Notification only"
        case .command(let a):
            return a.shellCommand.map { "\(a.shell) -c \($0)" }
                ?? a.steps.map {
                    $0.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
                }.joined(separator: "\n")
        case .script(let a):
            return
                ([a.interpreter == .executable ? nil : a.interpreter.rawValue, a.path] + a.arguments)
                .compactMap { $0 }.joined(separator: " ")
        case .ai(let a): return a.prompt
        case .openApp(let a): return "Open \(a.app)"
        case .openURL(let a): return "Open \(a.url)"
        case .file(let a):
            return "\(a.operation.rawValue) \(a.path)" + (a.destination.map { " → \($0)" } ?? "")
        }
    }

    public func validate() throws {
        func path(_ value: String?, _ label: String) throws {
            if let value { try requireAbsolute(value, label) }
        }
        for variable in environment {
            guard variable.name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
                throw RecallError.invalid(
                    "'\(variable.name)' is not a valid environment variable name.")
            }
            guard
                variable.name.wholeMatch(
                    of:
                        /PATH|HOME|FPATH|IFS|PS4|SHELLOPTS|BASHOPTS|PROMPT_COMMAND|DYLD_.*|LD_.*|BASH_ENV|ENV|ZDOTDIR|NODE_OPTIONS|NODE_PATH|PYTHONSTARTUP|PYTHONPATH|PYTHONHOME|PERL5OPT|PERL5LIB|RUBYOPT|RUBYLIB|GIT_(SSH|SSH_COMMAND|CONFIG.*|EXEC_PATH|EXTERNAL_DIFF|PAGER|EDITOR|ASKPASS)/
                ) == nil
            else {
                throw RecallError.invalid(
                    "\(variable.name) can make a program run different code, so it cannot be set on a task. The command path is in Settings, and a script can set the others itself."
                )
            }
            if variable.secret, variable.value != nil {
                throw RecallError.invalid(
                    "Secret values are entered in the Recall app and kept in the Keychain, so leave the value of \(variable.name) empty."
                )
            }
            if !variable.secret,
                variable.name.uppercased().contains(/KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL/)
            {
                throw RecallError.invalid(
                    "\(variable.name) looks like a credential. Mark it as secret so its value is kept in the Keychain."
                )
            }
        }
        switch self {
        case .reminder: break
        case .command(let a):
            guard (a.shellCommand == nil) != a.steps.isEmpty else {
                throw RecallError.invalid("Give either steps or shellCommand, not both.")
            }
            if let command = a.shellCommand,
                command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw RecallError.invalid("The shell command is empty.")
            }
            // A relative path would depend on which folder the runner happens to be in, not on the one shown for approval.
            guard
                a.steps.allSatisfy({ step in
                    step.first.map {
                        !$0.isEmpty
                            && ($0.hasPrefix("/") || $0.hasPrefix("~/") || !$0.contains("/"))
                    } ?? false
                })
            else {
                throw RecallError.invalid(
                    "Every step needs an executable: a full path, or a plain name such as git.")
            }
            if let argument = a.steps.flatMap({ $0.dropFirst() }).first(where: {
                $0.hasPrefix("~/")
            }) {
                throw RecallError.invalid(
                    "Arguments are passed exactly as written, so '\(argument)' would not find your home folder. Use the full path."
                )
            }
            guard ["/bin/zsh", "/bin/bash", "/bin/sh"].contains(a.shell) else {
                throw RecallError.invalid("shell must be /bin/zsh, /bin/bash or /bin/sh.")
            }
            try path(a.workingDirectory, "The working directory")
        case .script(let a):
            try path(a.path, "The script path")
            try path(a.workingDirectory, "The working directory")
        case .ai(let a):
            guard !a.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RecallError.invalid("An AI task needs a prompt.")
            }
            try path(a.workingDirectory, "The working directory")
            try a.additionalDirectories.forEach { try path($0, "Each additional directory") }
            try path(a.outputPath, "The output path")
            if let model = a.model, model.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\[\]-]*/) == nil {
                throw RecallError.invalid("'\(model)' is not a valid model name.")
            }
            guard a.access == .custom || a.allowedTools.isEmpty else {
                throw RecallError.invalid("allowedTools only applies when access is 'custom'.")
            }
            guard a.access != .custom || !a.allowedTools.isEmpty else {
                throw RecallError.invalid("Custom access needs at least one allowed tool.")
            }
            // Only exact commands: a wildcard such as Bash(git *) or Bash(*-*) can be stretched into running anything. Tools outside this list would bypass the folder limits or the web switch.
            for tool in a.allowedTools
            where tool.wholeMatch(
                of: /Read|Glob|Grep|Edit|Write|Bash\([^()*\n]*[^()*\s][^()*\n]*\)/) == nil
            {
                throw RecallError.invalid(
                    "'\(tool)' is not allowed. Use Read, Glob, Grep, Edit, Write, or one exact command such as Bash(git status), without wildcards."
                )
            }
            try a.validateLocations()
        case .openApp(let a):
            guard !a.app.isEmpty else { throw RecallError.invalid("Name the application to open.") }
        case .openURL(let a):
            // Other schemes can run Shortcuts, mount servers or open files, which is more than "open a web address" says.
            guard let url = URL(string: a.url),
                ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil
            else { throw RecallError.invalid("Enter a web address such as https://example.com.") }
        case .file(let a):
            try path(a.path, "The path")
            try path(a.destination, "The destination")
            if a.operation == .copy || a.operation == .move, a.destination == nil {
                throw RecallError.invalid("Copy and move need a destination.")
            }
        }
    }
}

extension Action: Codable {
    private enum Key: CodingKey { case type }

    public init(from decoder: Decoder) throws {
        switch try decoder.container(keyedBy: Key.self).decode(TaskType.self, forKey: .type) {
        case .reminder: self = .reminder
        case .command: self = .command(try CommandAction(from: decoder))
        case .script: self = .script(try ScriptAction(from: decoder))
        case .ai: self = .ai(try AIAction(from: decoder))
        case .openApp: self = .openApp(try OpenAppAction(from: decoder))
        case .openURL: self = .openURL(try OpenURLAction(from: decoder))
        case .file: self = .file(try FileAction(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(type, forKey: .type)
        switch self {
        case .reminder: break
        case .command(let a): try a.encode(to: encoder)
        case .script(let a): try a.encode(to: encoder)
        case .ai(let a): try a.encode(to: encoder)
        case .openApp(let a): try a.encode(to: encoder)
        case .openURL(let a): try a.encode(to: encoder)
        case .file(let a): try a.encode(to: encoder)
        }
    }
}

/// An extra check made when a task comes due. If it does not hold, that occurrence is recorded as skipped.
public struct FileCondition: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case exists, missing }
    public var kind: Kind
    public var path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }

    public var holds: Bool {
        FileManager.default.fileExists(atPath: path.expandingTilde) == (kind == .exists)
    }
}

public struct TaskOptions: Codable, Equatable, Sendable {
    /// Reminders: post the notification. Other tasks: also covers "Claude finished" and similar results.
    public var notify: Bool
    public var notifyOnSuccess: Bool
    public var notifyOnFailure: Bool
    /// Ask in a notification before every run, even after approval.
    public var confirmEachRun: Bool
    public var timeoutSeconds: Int
    public var maxRetries: Int
    public var retryDelaySeconds: Int
    public var missedPolicy: MissedPolicy
    public var missedWindowMinutes: Int
    /// Reminders: repeat the notification at this interval until the reminder is marked done.
    public var followUpMinutes: Int?

    public init(
        notify: Bool = true, notifyOnSuccess: Bool = false, notifyOnFailure: Bool = true,
        confirmEachRun: Bool = false, timeoutSeconds: Int = 600, maxRetries: Int = 0,
        retryDelaySeconds: Int = 60, missedPolicy: MissedPolicy = .run,
        missedWindowMinutes: Int = 60, followUpMinutes: Int? = nil
    ) {
        self.notify = notify
        self.notifyOnSuccess = notifyOnSuccess
        self.notifyOnFailure = notifyOnFailure
        self.confirmEachRun = confirmEachRun
        self.timeoutSeconds = timeoutSeconds
        self.maxRetries = maxRetries
        self.retryDelaySeconds = retryDelaySeconds
        self.missedPolicy = missedPolicy
        self.missedWindowMinutes = missedWindowMinutes
        self.followUpMinutes = followUpMinutes
    }

    /// Late reminders are still useful. Late commands may not be, so by default they ask first.
    public static func defaults(for type: TaskType, settings: AppSettings = AppSettings())
        -> TaskOptions
    {
        switch type {
        case .reminder: TaskOptions()
        case .ai:
            TaskOptions(
                notifyOnSuccess: true, confirmEachRun: settings.confirmNewCommands,
                timeoutSeconds: max(1800, settings.defaultTimeoutSeconds),
                missedPolicy: settings.missedCommandPolicy)
        default:
            TaskOptions(
                confirmEachRun: settings.confirmNewCommands,
                timeoutSeconds: settings.defaultTimeoutSeconds,
                missedPolicy: settings.missedCommandPolicy)
        }
    }

    public func validate() throws {
        guard (1...86_400).contains(timeoutSeconds) else {
            throw RecallError.invalid("The timeout must be between 1 second and 24 hours.")
        }
        guard (0...20).contains(maxRetries) else {
            throw RecallError.invalid("Retries must be between 0 and 20.")
        }
        guard (1...86_400).contains(retryDelaySeconds) else {
            throw RecallError.invalid("The retry delay must be between 1 second and 24 hours.")
        }
        guard (1...525_600).contains(missedWindowMinutes) else {
            throw RecallError.invalid("The missed-task window must be between 1 minute and 1 year.")
        }
        guard followUpMinutes.map({ (1...525_600).contains($0) }) ?? true else {
            throw RecallError.invalid("The follow-up interval must be between 1 minute and 1 year.")
        }
    }
}

public struct RecallTask: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var notes: String
    public var category: String?
    public var tags: [String]
    public var action: Action
    public var schedule: Schedule
    public var condition: FileCondition?
    public var options: TaskOptions
    public var status: TaskStatus = .active
    public var createdBy: Actor = .user
    public var createdAt = Date()
    public var updatedAt = Date()

    /// Next occurrence of the schedule itself. Snoozing never touches it.
    public internal(set) var nextRunAt: Date?
    public internal(set) var snoozedUntil: Date?
    public internal(set) var followUpAt: Date?
    /// Set when a reminder has been shown (or a one-time run was missed) and is waiting for Done.
    public internal(set) var awaitingSince: Date?
    public internal(set) var lastRunAt: Date?
    public internal(set) var lastStatus: ExecutionStatus?
    /// Fingerprint of what the user approved: the action, its file condition and its limits. Changing any of them makes it stale. The schedule is left out on purpose, so Claude can move an approved task without a new approval.
    public internal(set) var approvedHash: String?
    /// Who last changed anything the approval covers, which matters more on an approval screen than who first made the task.
    public internal(set) var actionBy: Actor = .user

    public init(
        title: String, notes: String = "", category: String? = nil, tags: [String] = [],
        action: Action = .reminder, schedule: Schedule, condition: FileCondition? = nil,
        options: TaskOptions? = nil
    ) {
        id = UUID().uuidString.lowercased()
        self.title = title
        self.notes = notes
        self.category = category
        self.tags = tags
        self.action = action
        self.schedule = schedule
        self.condition = condition
        self.options = options ?? .defaults(for: action.type)
    }

    public var type: TaskType { action.type }

    /// When the scheduler will next act on this task. A snooze replaces everything else until it passes.
    public var dueAt: Date? {
        status == .active ? snoozedUntil ?? [nextRunAt, followUpAt].compactMap { $0 }.min() : nil
    }

    public var approvalHash: String {
        struct Approved: Encodable {
            let action: Action
            let condition: FileCondition?
            let confirmEachRun: Bool
            let missedPolicy: MissedPolicy
            let missedWindowMinutes: Int
            let maxRetries: Int
            let timeoutSeconds: Int
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data =
            (try? encoder.encode(
                Approved(
                    action: action, condition: condition, confirmEachRun: options.confirmEachRun,
                    missedPolicy: options.missedPolicy,
                    missedWindowMinutes: options.missedWindowMinutes,
                    maxRetries: options.maxRetries, timeoutSeconds: options.timeoutSeconds)))
            ?? Data(UUID().uuidString.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Reminders only show a notification. Everything else acts on the Mac and needs the user's approval first.
    public var needsApproval: Bool { type != .reminder && approvedHash != approvalHash }

    /// Turning down something Claude added removes it. A task you made or approved before is only paused, because deleting it would throw away your own work.
    public var rejectingDeletes: Bool { createdBy == .claude && approvedHash == nil }

    public func isOverdue(at now: Date = Date()) -> Bool {
        status == .active && (snoozedUntil ?? .distantPast) <= now
            && (awaitingSince != nil || dueAt.map { $0 < now } == true)
    }

    public func validate() throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecallError.invalid("Give the task a title.")
        }
        guard title.count <= 500, notes.count <= 100_000 else {
            throw RecallError.invalid("The title or description is too long.")
        }
        guard (category ?? "").count <= 100, tags.count <= 50, tags.allSatisfy({ $0.count <= 100 })
        else {
            throw RecallError.invalid("Use a category of up to 100 characters and at most 50 tags.")
        }
        guard (try JSONEncoder().encode(action)).count <= 200_000 else {
            throw RecallError.invalid("The command or prompt is too long.")
        }
        if let condition { try requireAbsolute(condition.path, "The file condition") }
        try schedule.validate()
        try action.validate()
        try options.validate()
        if schedule.afterTaskID == id {
            throw RecallError.invalid("A task cannot run after itself.")
        }
    }
}

public struct Execution: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var taskID: String
    public var taskTitle: String
    public var taskType: TaskType
    /// schedule, snooze, followUp, manual, or a Trigger name. A retry keeps the trigger of the first attempt.
    public var trigger: String
    public var requestedBy: Actor
    public var scheduledAt: Date
    public var runAfter: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var status: ExecutionStatus
    public var exitCode: Int?
    public var error: String?
    public var attempt: Int
    public var pid: Int32?
    public var cancelRequested: Bool

    public var duration: TimeInterval? {
        startedAt.map { (endedAt ?? Date()).timeIntervalSince($0) }
    }
}

public struct ExecutionOutput: Codable, Equatable, Sendable {
    public var stdout = ""
    public var stderr = ""
    public init(stdout: String = "", stderr: String = "") {
        self.stdout = stdout
        self.stderr = stderr
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var schedulerPaused = false
    public var notificationsEnabled = true
    public var maxConcurrent = 4
    /// How late a task may start before it counts as missed.
    public var missedGraceSeconds = 120
    public var missedCommandPolicy = MissedPolicy.ask
    public var confirmNewCommands = false
    public var defaultTimeoutSeconds = 600
    public var defaultSnoozeMinutes = 60
    public var defaultWorkingDirectory = "~"
    public var commandPath =
        "/opt/homebrew/bin:/usr/local/bin:~/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// Empty means search the usual install locations.
    public var claudePath = ""
    public var logRetentionDays = 90
    public var maxLogMegabytes = 200
    public var maxOutputKilobytes = 1024

    public init() {}

    var clamped: AppSettings {
        func limit(_ value: Int, _ range: ClosedRange<Int>) -> Int {
            min(max(value, range.lowerBound), range.upperBound)
        }
        var result = self
        result.maxConcurrent = limit(maxConcurrent, 1...32)
        result.missedGraceSeconds = limit(missedGraceSeconds, 0...86_400)
        result.defaultTimeoutSeconds = limit(defaultTimeoutSeconds, 1...86_400)
        result.defaultSnoozeMinutes = limit(defaultSnoozeMinutes, 1...525_600)
        result.logRetentionDays = limit(logRetentionDays, 1...3650)
        result.maxLogMegabytes = limit(maxLogMegabytes, 1...100_000)
        result.maxOutputKilobytes = limit(maxOutputKilobytes, 16...16_384)
        return result
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        schedulerPaused =
            try c.decodeIfPresent(Bool.self, forKey: .schedulerPaused) ?? d.schedulerPaused
        notificationsEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .notificationsEnabled)
            ?? d.notificationsEnabled
        maxConcurrent = try c.decodeIfPresent(Int.self, forKey: .maxConcurrent) ?? d.maxConcurrent
        missedGraceSeconds =
            try c.decodeIfPresent(Int.self, forKey: .missedGraceSeconds) ?? d.missedGraceSeconds
        missedCommandPolicy =
            try c.decodeIfPresent(MissedPolicy.self, forKey: .missedCommandPolicy)
            ?? d.missedCommandPolicy
        confirmNewCommands =
            try c.decodeIfPresent(Bool.self, forKey: .confirmNewCommands) ?? d.confirmNewCommands
        defaultTimeoutSeconds =
            try c.decodeIfPresent(Int.self, forKey: .defaultTimeoutSeconds)
            ?? d.defaultTimeoutSeconds
        defaultSnoozeMinutes =
            try c.decodeIfPresent(Int.self, forKey: .defaultSnoozeMinutes) ?? d.defaultSnoozeMinutes
        defaultWorkingDirectory =
            try c.decodeIfPresent(String.self, forKey: .defaultWorkingDirectory)
            ?? d.defaultWorkingDirectory
        commandPath = try c.decodeIfPresent(String.self, forKey: .commandPath) ?? d.commandPath
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath) ?? d.claudePath
        logRetentionDays =
            try c.decodeIfPresent(Int.self, forKey: .logRetentionDays) ?? d.logRetentionDays
        maxLogMegabytes =
            try c.decodeIfPresent(Int.self, forKey: .maxLogMegabytes) ?? d.maxLogMegabytes
        maxOutputKilobytes =
            try c.decodeIfPresent(Int.self, forKey: .maxOutputKilobytes) ?? d.maxOutputKilobytes
    }
}

public struct SchedulerStatus: Codable, Equatable, Sendable {
    public var running: Bool
    public var paused: Bool
    public var lastHeartbeat: Date?
    public var runningTasks: Int
    public var overdue: Int
    public var dueToday: Int
    public var nextDueAt: Date?
    /// Whether macOS shows Recall's notifications. Nil until the runner has checked.
    public var notificationsAllowed: Bool?

    /// Why a new task might not reach the user, if anything stands in the way.
    public var warning: String? {
        if !running {
            return
                "Recall's background runner is not running, so nothing will fire. Open the Recall app to start it."
        }
        if notificationsAllowed == false {
            return
                "macOS notifications are off for Recall, so no banner will appear. Turn them on in System Settings > Notifications > Recall."
        }
        return nil
    }
}

/// Quick snooze choices, shared by the menu bar, the main window and notifications.
public enum Snooze: String, CaseIterable, Sendable {
    case fifteenMinutes, thirtyMinutes, oneHour, threeHours, tomorrow, threeDays, oneWeek

    public var label: String {
        switch self {
        case .fifteenMinutes: "15 minutes"
        case .thirtyMinutes: "30 minutes"
        case .oneHour: "1 hour"
        case .threeHours: "3 hours"
        case .tomorrow: "Tomorrow"
        case .threeDays: "3 days"
        case .oneWeek: "1 week"
        }
    }

    /// Day-based choices keep the current time of day across daylight-saving changes.
    public func date(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .fifteenMinutes: now.addingTimeInterval(900)
        case .thirtyMinutes: now.addingTimeInterval(1800)
        case .oneHour: now.addingTimeInterval(3600)
        case .threeHours: now.addingTimeInterval(10_800)
        case .tomorrow:
            calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        case .threeDays:
            calendar.date(byAdding: .day, value: 3, to: now) ?? now.addingTimeInterval(259_200)
        case .oneWeek:
            calendar.date(byAdding: .day, value: 7, to: now) ?? now.addingTimeInterval(604_800)
        }
    }
}

func requireAbsolute(_ path: String, _ label: String) throws {
    guard path.hasPrefix("/") || path == "~" || path.hasPrefix("~/") else {
        throw RecallError.invalid("\(label) must be an absolute path or start with ~/.")
    }
    guard path.count <= 4096, !path.contains("\0") else {
        throw RecallError.invalid("\(label) is not a valid path.")
    }
}

extension String {
    public var expandingTilde: String { (self as NSString).expandingTildeInPath }
}
