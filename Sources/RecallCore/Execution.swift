import AppKit
import Foundation

public enum ProcessInspector {
    /// A pid plus its start time identifies a process even after the pid is reused.
    static func startTime(_ pid: Int32) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let time = info.kp_proc.p_starttime
        return Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }

    /// Foundation starts each child as the leader of its own process group, so signalling the group also reaches anything the child started.
    static func terminateGroup(_ pid: Int32) {
        guard pid > 1, pid != getpgrp() else { return }
        let started = startTime(pid)
        kill(-pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            // If the id now belongs to a different process, ours is long gone.
            let current = startTime(pid)
            if current == nil || current == started { kill(-pid, SIGKILL) }
        }
    }
}

/// Finds an app the way people refer to one: by path, bundle identifier, or the name shown in Finder.
enum AppLocator {
    static func locate(_ app: String) -> URL? {
        if app.contains("/") {
            return FileManager.default.fileExists(atPath: app.expandingTilde)
                ? URL(fileURLWithPath: app.expandingTilde) : nil
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) ?? byName(app)
    }

    static func byName(_ name: String) -> URL? {
        let wanted = name.lowercased().hasSuffix(".app") ? name : name + ".app"
        return installed().first {
            $0.lastPathComponent.caseInsensitiveCompare(wanted) == .orderedSame
        }
    }

    /// Names of installed apps that appear in `text` as whole words. "YouTube Music" does not also count as "Music".
    static func mentioned(in text: String) -> [String] {
        let names = Set(installed().map { $0.deletingPathExtension().lastPathComponent }).filter {
            text.range(
                of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b",
                options: [.regularExpression, .caseInsensitive]) != nil
        }
        return names.filter { name in
            !names.contains { $0.count > name.count && $0.localizedCaseInsensitiveContains(name) }
        }.sorted()
    }

    private static func installed() -> [URL] {
        func contents(_ folder: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? []
        }
        return ["/Applications", "~/Applications", "/System/Applications"].flatMap { root in
            let top = contents(URL(fileURLWithPath: root.expandingTilde, isDirectory: true))
            // One level down covers Utilities, and the folder where Chrome keeps web apps.
            return
                (top
                + top.filter { $0.pathExtension != "app" && $0.hasDirectoryPath }.flatMap(contents))
                .filter { $0.pathExtension == "app" }
        }
    }
}

extension Action {
    /// Replaces an app's name with the path it leads to, so the approval shows and covers the app that will really open. Throws when there is no such app, which is better found out now than when the task runs.
    public func resolvingApp() throws -> Action {
        guard case .openApp(let action) = self, !action.app.isEmpty else { return self }
        guard let url = AppLocator.locate(action.app) else {
            throw RecallError.invalid(
                "There is no app called '\(action.app)' on this Mac. Choose it from the Applications folder."
            )
        }
        let isName =
            !action.app.contains("/")
            && NSWorkspace.shared.urlForApplication(withBundleIdentifier: action.app) == nil
        return isName ? .openApp(OpenAppAction(app: url.path)) : self
    }
}

/// One process to start: an executable and an argument array, never a joined string.
public struct Invocation: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String
    public var environment: [String: String]
    public var input: String?
}

/// Collects a stream up to a limit, keeping the end, where errors normally are.
final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var dropped = false
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.withLock {
            data.append(chunk)
            // Trim at double the limit so a chatty process does not cause a copy on every read.
            if data.count > limit * 2 {
                data = Data(data.suffix(limit))
                dropped = true
            }
        }
    }

    /// `last` returns only that much of the end, to follow a live run without copying the whole log each time.
    func text(redacting secrets: [String], last: Int? = nil) -> String {
        let limit = min(last ?? self.limit, self.limit)
        var (bytes, trimmed) = lock.withLock { (data, dropped) }
        if bytes.count > limit * 2 { (bytes, trimmed) = (bytes.suffix(limit * 2), true) }
        var text = secrets.reduce(String(decoding: bytes, as: UTF8.self)) {
            $0.replacingOccurrences(of: $1, with: "••••••")
        }
        // Trimming may have cut a secret in half, leaving a tail that no longer matches, so drop as much as the longest one could leave.
        if trimmed { text = String(text.dropFirst(secrets.map(\.count).max() ?? 0)) }
        let tooLong = text.utf8.count > limit
        if tooLong { text = String(decoding: text.utf8.suffix(limit), as: UTF8.self) }
        return trimmed || tooLong
            ? "[\(last == nil ? "Earlier output was removed to stay within the size limit" : "Only the latest output is saved while a run is in progress")]\n"
                + text : text
    }
}

final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    private var stopReason: ExecutionStatus?

    var reason: ExecutionStatus? { lock.withLock { stopReason } }

    func started(_ pid: Int32) {
        let stopNow = lock.withLock {
            self.pid = pid
            return stopReason != nil
        }
        if stopNow { ProcessInspector.terminateGroup(pid) }
    }

    func ended() { lock.withLock { pid = nil } }

    func stop(_ reason: ExecutionStatus) {
        let target = lock.withLock { () -> Int32? in
            guard stopReason == nil else { return nil }
            stopReason = reason
            return pid
        }
        if let target { ProcessInspector.terminateGroup(target) }
    }
}

public struct SystemExecutor: Executor {
    let ai: AIProvider

    public init(ai: AIProvider = ClaudeCodeProvider()) { self.ai = ai }

    public func run(
        _ job: Job, onStart: @escaping @Sendable (Int32) -> Void,
        onOutput: @escaping @Sendable (ExecutionOutput) -> Void
    ) async -> Outcome {
        do {
            switch job.task.action {
            case .reminder: return Outcome(status: .succeeded)
            case .openApp(let action): return try await open(action)
            case .openURL(let action):
                guard let url = URL(string: action.url),
                    await MainActor.run(body: { NSWorkspace.shared.open(url) })
                else { throw RecallError.invalid("macOS could not open \(action.url).") }
                return Outcome(status: .succeeded)
            case .file(let action): return try perform(action)
            case .command, .script, .ai:
                return try await runProcesses(job, onStart: onStart, onOutput: onOutput)
            }
        } catch {
            return Outcome(status: .failed, error: error.localizedDescription)
        }
    }

    private func runProcesses(
        _ job: Job, onStart: @escaping @Sendable (Int32) -> Void,
        onOutput: @escaping @Sendable (ExecutionOutput) -> Void
    ) async throws -> Outcome {
        let secrets = try job.task.action.environment.filter(\.secret).map { variable in
            guard let value = Secrets.read(taskID: job.task.id, name: variable.name) else {
                throw RecallError.invalid(
                    "The secret \(variable.name) could not be read. Edit the task in Recall and enter it again."
                )
            }
            return (variable.name, value)
        }
        let invocations = try Self.invocations(
            for: job, secrets: Dictionary(secrets) { $1 }, ai: ai)
        // Very short values would redact ordinary text and are not worth protecting this way.
        let redact = secrets.map(\.1).filter { $0.count >= 4 }.sorted { $0.count > $1.count }
        let limit = job.settings.maxOutputKilobytes * 1024
        let stdout = OutputBuffer(limit: limit)
        let stderr = OutputBuffer(limit: limit)
        let process = RunningProcess()
        let capture = { @Sendable (last: Int?) in
            ExecutionOutput(
                stdout: stdout.text(redacting: redact, last: last),
                stderr: stderr.text(redacting: redact, last: last))
        }

        let timer = Task {
            try await Task.sleep(for: .seconds(job.task.options.timeoutSeconds))
            process.stop(.timedOut)
        }
        let live = Task {
            var last = ExecutionOutput()
            while true {
                try await Task.sleep(for: .seconds(2))
                // Every save rewrites the row, so a chatty command must not write its whole log each time. The full log is saved once at the end.
                let current = capture(65_536)
                if current != last {
                    onOutput(current)
                    last = current
                }
            }
        }
        defer {
            timer.cancel()
            live.cancel()
        }

        var code: Int32 = 0
        for invocation in invocations {
            code = try await withTaskCancellationHandler {
                try await Self.launch(invocation, process, stdout, stderr, onStart)
            } onCancel: {
                process.stop(.cancelled)
            }
            if code != 0 || process.reason != nil { break }
        }
        let output = capture(nil)
        if let reason = process.reason {
            return Outcome(
                status: reason, exitCode: Int(code),
                error: reason == .timedOut
                    ? "Stopped after \(job.task.options.timeoutSeconds) seconds."
                    : "Stopped by you.", output: output)
        }
        if case .ai(let action) = job.task.action {
            return try finishAI(action, ai.outcome(exitCode: code, output: output))
        }
        return Outcome(
            status: code == 0 ? .succeeded : .failed, exitCode: Int(code),
            error: code == 0 ? nil : "Exited with code \(code).", output: output)
    }

    private func finishAI(_ action: AIAction, _ outcome: Outcome) throws -> Outcome {
        guard outcome.status == .succeeded, let path = action.outputPath?.expandingTilde else {
            return outcome
        }
        do {
            // Folders may have been swapped for links while Claude was working.
            try action.validateLocations()
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try outcome.output.stdout.write(toFile: path, atomically: true, encoding: .utf8)
            return outcome
        } catch {
            return Outcome(
                status: .failed, exitCode: outcome.exitCode,
                error:
                    "Claude finished, but the result could not be saved to \(path): \(error.localizedDescription)",
                output: outcome.output)
        }
    }

    static func invocations(for job: Job, secrets: [String: String], ai: AIProvider) throws
        -> [Invocation]
    {
        let settings = job.settings
        var environment = baseEnvironment(settings)
        for variable in job.task.action.environment {
            environment[variable.name] =
                variable.secret ? secrets[variable.name] : variable.value ?? ""
        }
        func directory(_ path: String?) -> String {
            (path ?? settings.defaultWorkingDirectory).expandingTilde
        }

        switch job.task.action {
        case .command(let action):
            if let command = action.shellCommand {
                return [
                    Invocation(
                        executable: action.shell, arguments: ["-c", command],
                        workingDirectory: directory(action.workingDirectory),
                        environment: environment)
                ]
            }
            return try action.steps.map { step in
                Invocation(
                    executable: try resolve(step[0], environment),
                    arguments: Array(step.dropFirst()),
                    workingDirectory: directory(action.workingDirectory), environment: environment)
            }
        case .script(let action):
            let path = action.path.expandingTilde
            guard FileManager.default.fileExists(atPath: path) else {
                throw RecallError.invalid("The script \(path) does not exist.")
            }
            let direct = action.interpreter == .executable
            return [
                Invocation(
                    executable: try resolve(
                        direct ? path : action.interpreter.rawValue, environment),
                    arguments: (direct ? [] : [path]) + action.arguments,
                    workingDirectory: directory(
                        action.workingDirectory ?? (path as NSString).deletingLastPathComponent),
                    environment: environment)
            ]
        case .ai(let action):
            return [try ai.invocation(for: action, settings: settings, environment: environment)]
        default: return []
        }
    }

    /// Children get a small, known environment instead of inheriting whatever the runner was started with.
    static func baseEnvironment(_ settings: AppSettings) -> [String: String] {
        [
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
            "SHELL": "/bin/zsh", "TMPDIR": NSTemporaryDirectory(), "LANG": "en_GB.UTF-8",
            "PATH": settings.commandPath.split(separator: ":").map { String($0).expandingTilde }
                .joined(separator: ":"),
        ]
    }

    static func resolve(_ executable: String, _ environment: [String: String]) throws -> String {
        let candidates =
            executable.contains("/")
            ? [executable.expandingTilde]
            : (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(executable)" }
        guard
            let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }
            )
        else {
            throw RecallError.invalid(
                executable.contains("/")
                    ? "\(executable) does not exist or is not executable."
                    : "'\(executable)' was not found. Use its full path, or add its folder to the command path in Settings."
            )
        }
        return found
    }

    static func launch(
        _ invocation: Invocation, _ handle: RunningProcess, _ stdout: OutputBuffer,
        _ stderr: OutputBuffer, _ onStart: @Sendable (Int32) -> Void
    ) async throws -> Int32 {
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: invocation.workingDirectory, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw RecallError.invalid(
                "The working directory \(invocation.workingDirectory) does not exist.")
        }
        let process = Process()
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.currentDirectoryURL = URL(fileURLWithPath: invocation.workingDirectory)
        process.standardOutput = out
        process.standardError = err
        process.standardInput = invocation.input == nil ? FileHandle.nullDevice : input

        let closed = DispatchGroup()
        for (pipe, buffer) in [(out, stdout), (err, stderr)] {
            closed.enter()
            pipe.fileHandleForReading.readabilityHandler = { file in
                let chunk = file.availableData
                if chunk.isEmpty {
                    file.readabilityHandler = nil
                    closed.leave()
                } else {
                    buffer.append(chunk)
                }
            }
        }
        // A plain continuation rather than anything that ends early on cancellation: the result may only be recorded once the process has really gone.
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                // Report death by signal the way shells do.
                continuation.resume(
                    returning: process.terminationReason == .uncaughtSignal
                        ? 128 + process.terminationStatus : process.terminationStatus)
            }
            do { try process.run() } catch {
                [out, err].forEach { $0.fileHandleForReading.readabilityHandler = nil }
                continuation.resume(throwing: error)
                return
            }
            onStart(process.processIdentifier)
            handle.started(process.processIdentifier)
            if let text = invocation.input {
                // Written off this thread: a prompt larger than the pipe buffer would otherwise block. The child may exit without reading it, which is not an error here.
                let writer = input.fileHandleForWriting
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global().async {
                    try? writer.write(contentsOf: Data(text.utf8))
                    try? writer.close()
                }
            }
        }
        handle.ended()
        // The main process obeyed the request to stop. Anything it started and left behind had the same signal and must not outlive it.
        if handle.reason != nil { kill(-process.processIdentifier, SIGKILL) }
        // A background grandchild can hold the pipe open for ever, so only wait briefly for the last output.
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                _ = closed.wait(timeout: .now() + 2)
                continuation.resume()
            }
        }
        [out, err].forEach { $0.fileHandleForReading.readabilityHandler = nil }
        return code
    }

    private func open(_ action: OpenAppAction) async throws -> Outcome {
        guard let url = AppLocator.locate(action.app) else {
            throw RecallError.invalid("No application found for \(action.app).")
        }
        _ = try await NSWorkspace.shared.openApplication(
            at: url, configuration: NSWorkspace.OpenConfiguration())
        return Outcome(status: .succeeded)
    }

    /// Copy and move refuse to overwrite, and delete always goes to the Trash, so every operation can be undone.
    private func perform(_ action: FileAction) throws -> Outcome {
        let files = FileManager.default
        let source = URL(fileURLWithPath: action.path.expandingTilde)
        var target = URL(fileURLWithPath: (action.destination ?? action.path).expandingTilde)
        var isDirectory: ObjCBool = false
        if action.operation == .copy || action.operation == .move,
            files.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue
        {
            target.appendPathComponent(source.lastPathComponent)
        }
        switch action.operation {
        case .copy: try files.copyItem(at: source, to: target)
        case .move: try files.moveItem(at: source, to: target)
        case .trash: try files.trashItem(at: source, resultingItemURL: nil)
        case .createFolder: try files.createDirectory(at: source, withIntermediateDirectories: true)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([source])
        }
        return Outcome(
            status: .succeeded,
            output: ExecutionOutput(stdout: "\(action.operation.rawValue): \(target.path)"))
    }
}
