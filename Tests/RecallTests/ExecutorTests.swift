import Foundation
import Testing

@testable import RecallCore

/// These start real, harmless processes.
@Suite struct ExecutorTests {
    func job(_ action: Action, timeout: Int = 20, settings: AppSettings = AppSettings()) -> Job {
        var task = RecallTask(title: "Test", action: action, schedule: .once(Date()))
        task.options.timeoutSeconds = timeout
        let execution = Execution(
            id: "e", taskID: task.id, taskTitle: task.title, taskType: task.type, trigger: "manual",
            requestedBy: .user, scheduledAt: Date(), runAfter: Date(), startedAt: Date(),
            endedAt: nil, status: .running, exitCode: nil, error: nil, attempt: 1, pid: nil,
            cancelRequested: false)
        return Job(execution: execution, task: task, settings: settings)
    }

    func run(
        _ action: Action, timeout: Int = 20, settings: AppSettings = AppSettings(),
        ai: AIProvider = ClaudeCodeProvider()
    ) async -> Outcome {
        await SystemExecutor(ai: ai).run(
            job(action, timeout: timeout, settings: settings), onStart: { _ in }, onOutput: { _ in }
        )
    }

    func script(_ text: String, named name: String = "claude") throws -> String {
        let file = try temporaryFolder().appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    @Test func argumentsAreNeverInterpretedByAShell() async {
        let outcome = await run(
            .command(CommandAction(steps: [["/bin/echo", "$HOME; rm -rf /", "`id`", "a b"]])))
        #expect(outcome.output.stdout == "$HOME; rm -rf / `id` a b\n")
        #expect(outcome.status == .succeeded && outcome.exitCode == 0)
    }

    @Test func shellModeCapturesBothStreamsAndTheExitCode() async {
        let outcome = await run(
            .command(CommandAction(shellCommand: "echo out; echo err >&2; exit 3")))
        #expect(outcome.output == ExecutionOutput(stdout: "out\n", stderr: "err\n"))
        #expect(outcome.status == .failed && outcome.exitCode == 3)
    }

    @Test func stepsStopAtTheFirstFailure() async {
        let outcome = await run(
            .command(
                CommandAction(steps: [
                    ["/bin/echo", "one"], ["/usr/bin/false"], ["/bin/echo", "three"],
                ])))
        #expect(outcome.output.stdout == "one\n" && outcome.status == .failed)
    }

    @Test func scriptsRunWithArgumentsEnvironmentAndFolder() async throws {
        let path = try script("echo \"$1 $MODE $(pwd)\"", named: "s.sh")
        let outcome = await run(
            .script(
                ScriptAction(
                    path: path, arguments: ["hi there"],
                    environment: [EnvironmentVariable(name: "MODE", value: "test")])))
        #expect(outcome.output.stdout.hasPrefix("hi there test /"))
        #expect(outcome.output.stdout.contains("recall-tests"))
        #expect(
            await run(.script(ScriptAction(path: "/nope.sh"))).error?.contains("does not exist")
                == true)
    }

    @Test func childrenDoNotInheritTheRunnersEnvironment() async {
        setenv("RECALL_LEAK_TEST", "leaked", 1)
        let outcome = await run(.command(CommandAction(steps: [["/usr/bin/env"]])))
        #expect(
            !outcome.output.stdout.contains("RECALL_LEAK_TEST")
                && outcome.output.stdout.contains("PATH=/opt/homebrew/bin"))
    }

    @Test func timeoutEndsTheWholeProcessTree() async throws {
        let marker = "3\(Int.random(in: 100_000...999_999))"
        let started = Date()
        let outcome = await run(
            .command(
                CommandAction(shellCommand: "/bin/sleep \(marker) & /bin/sleep \(marker); wait")),
            timeout: 1)
        #expect(outcome.status == .timedOut && Date().timeIntervalSince(started) < 5)
        let left = await run(
            .command(CommandAction(steps: [["/usr/bin/pgrep", "-f", "sleep \(marker)"]])))
        #expect(left.exitCode == 1, "no process is left behind")
    }

    @Test func aProcessThatIgnoresTerminationIsKilled() async {
        let started = Date()
        let outcome = await run(
            .command(
                CommandAction(shellCommand: "trap '' TERM; while true; do /bin/sleep 0.2; done")),
            timeout: 1)
        #expect(outcome.status == .timedOut && Date().timeIntervalSince(started) < 12)
    }

    @Test func cancellingStopsPromptly() async throws {
        let job = job(.command(CommandAction(steps: [["/bin/sleep", "30"]])))
        let started = Date()
        let task = Task { await SystemExecutor().run(job, onStart: { _ in }, onOutput: { _ in }) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let outcome = await task.value
        #expect(
            outcome.status == .cancelled && outcome.exitCode == 143
                && Date().timeIntervalSince(started) < 5, "recorded only after the process has gone"
        )
    }

    @Test func aBackgroundChildHoldingThePipeDoesNotBlockTheResult() async {
        let started = Date()
        let outcome = await run(
            .command(CommandAction(shellCommand: "echo done; (/bin/sleep 8 &) ")))
        #expect(
            outcome.status == .succeeded && outcome.output.stdout == "done\n"
                && Date().timeIntervalSince(started) < 6)
    }

    @Test func outputIsLimitedAndKeepsTheEnd() async {
        var settings = AppSettings()
        settings.maxOutputKilobytes = 16
        let outcome = await run(
            .command(CommandAction(shellCommand: "/usr/bin/seq 1 200000; echo THE-END")),
            settings: settings)
        #expect(
            outcome.output.stdout.utf8.count < 17_000
                && outcome.output.stdout.hasSuffix("THE-END\n")
                && outcome.output.stdout.hasPrefix("[Earlier output"))
    }

    @Test func aLiveRunSavesOnlyTheEndAndAFinishedOneSavesEverything() async {
        let (saves, save) = AsyncStream.makeStream(of: ExecutionOutput.self)
        let outcome = await SystemExecutor().run(
            job(
                .command(
                    CommandAction(shellCommand: "/usr/bin/seq 1 50000; echo THE-END; /bin/sleep 3"))
            ), onStart: { _ in }, onOutput: { save.yield($0) })
        save.finish()
        let live = await saves.reduce(into: [String]()) { $0.append($1.stdout) }
        #expect(
            live.count == 1
                && live.allSatisfy {
                    $0.utf8.count < 66_000 && $0.hasPrefix("[Only the latest")
                        && $0.hasSuffix("THE-END\n")
                })
        #expect(
            outcome.output.stdout.hasPrefix("1\n2\n") && outcome.output.stdout.utf8.count > 280_000)
    }

    @Test func secretsAreRemovedFromOutput() {
        let buffer = OutputBuffer(limit: 1000)
        buffer.append(Data("token=hunter".utf8))
        buffer.append(Data("22 ok".utf8))
        #expect(buffer.text(redacting: ["hunter22"]) == "token=•••••• ok")
    }

    @Test func fileOperationsNeverOverwrite() async throws {
        let folder = try temporaryFolder()
        let a = folder.appendingPathComponent("a.txt")
        let b = folder.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        #expect(
            await run(.file(FileAction(operation: .move, path: a.path, destination: b.path))).status
                == .failed)
        #expect(try String(contentsOf: b, encoding: .utf8) == "b")
        #expect(
            await run(.file(FileAction(operation: .createFolder, path: folder.path + "/x/y")))
                .status == .succeeded)
        #expect(
            await run(
                .file(FileAction(operation: .copy, path: a.path, destination: folder.path + "/x/y"))
            ).status == .succeeded)
        #expect(FileManager.default.fileExists(atPath: folder.path + "/x/y/a.txt"))
    }

    // MARK: Claude

    func settings(claude path: String) -> AppSettings {
        var settings = AppSettings()
        settings.claudePath = path
        return settings
    }

    @Test func claudeIsNeverGivenUnrestrictedAccess() throws {
        let provider = ClaudeCodeProvider(mcpServer: "/x/RecallMCP")
        let settings = settings(claude: "/usr/bin/true")
        for access in AIAccess.allCases {
            let action = AIAction(
                prompt: "--dangerously-skip-permissions", workingDirectory: "/tmp", access: access,
                allowedTools: access == .custom ? ["Bash(git status)", "Read"] : [],
                recallAccess: true)
            let invocation = try provider.invocation(
                for: action, settings: settings, environment: [:])
            #expect(
                invocation.arguments.contains("--restricted")
                    && invocation.arguments.contains("--strict-mcp-config"))
            #expect(
                !invocation.arguments.joined(separator: " ").contains("angerously")
                    && !invocation.arguments.contains("bypassPermissions"),
                "the prompt is input, never an argument")
            #expect(invocation.input == action.prompt)
            #expect(
                invocation.arguments.contains {
                    $0.contains("--read-only") && $0.contains("RECALL_HOME")
                })
            let tools = invocation.arguments[invocation.arguments.firstIndex(of: "--tools")! + 1]
            #expect(
                tools
                    == [
                        .readOnly: "Read,Glob,Grep", .editFiles: "Read,Glob,Grep,Edit,Write",
                        .custom: "Bash,Read",
                    ][access])
        }
    }

    @Test func claudeResultIsCapturedAndSaved() async throws {
        let claude = try script(
            "#!/bin/sh\nread -r prompt\necho \"{\\\"result\\\":\\\"Got: $prompt\\\",\\\"is_error\\\":false}\""
        )
        let output = try temporaryFolder().appendingPathComponent("notes/result.md").path
        let outcome = await run(
            .ai(AIAction(prompt: "Summarise\n", workingDirectory: "/tmp", outputPath: output)),
            settings: settings(claude: claude))
        #expect(outcome.status == .succeeded && outcome.output.stdout == "Got: Summarise")
        #expect(try String(contentsOfFile: output, encoding: .utf8) == "Got: Summarise")
    }

    @Test func claudeFailuresAreReported() async throws {
        let action = Action.ai(AIAction(prompt: "x", workingDirectory: "/tmp"))
        #expect(
            await run(action, settings: settings(claude: "/nope/claude")).error?.contains(
                "not found") == true)
        let offline = await run(
            action,
            settings: settings(
                claude: try script(
                    "#!/bin/sh\necho '{\"result\":\"Connection error\",\"is_error\":true}'\nexit 1")
            ))
        #expect(offline.status == .failed && offline.error?.contains("Connection error") == true)
        let broken = await run(
            action,
            settings: settings(claude: try script("#!/bin/sh\necho 'please log in' >&2\nexit 1")))
        #expect(broken.status == .failed && broken.error?.contains("please log in") == true)
    }

    @Test func registeringReportsWhatClaudeSaid() async throws {
        let added = try await ClaudeCodeProvider.register(
            try script("#!/bin/sh\necho \"$@\""), settings: AppSettings())
        #expect(added.hasPrefix("mcp add --scope user recall -- /"))
        let taken = try script("#!/bin/sh\necho 'recall already exists' >&2\nexit 1")
        await #expect {
            try await ClaudeCodeProvider.register(taken, settings: AppSettings())
        } throws: { $0.localizedDescription.contains("recall already exists") }
    }

    @Test func aFailedClaudeTaskIsKept() async throws {
        let h = try Harness(
            executor: MockExecutor([Outcome(status: .failed, error: "Claude Code was not found.")]))
        let task = try h.add("Investigate", .ai(AIAction(prompt: "x", workingDirectory: "/tmp")))
        try await h.tick(advance: 60)
        let after = try h.store.task(task.id)
        #expect(after.status == .active && after.lastStatus == .failed)
        #expect(await h.notifier.kinds() == [.result])
    }

    @Test func draftsFromClaudeAreParsedStrictly() throws {
        let reply =
            #"{"structured_output":{"title":"Call the bank","schedule":{"kind":"once","startAt":"2026-03-03T10:00:00+00:00"},"action":{"type":"reminder"},"followUpMinutes":60}}"#
        let (task, missing) = try ClaudeCodeProvider.parseDraft(reply)
        #expect(missing == nil)
        #expect(
            task.title == "Call the bank" && task.schedule.startAt == date("2026-03-03 10:00")
                && task.options.followUpMinutes == 60)
        #expect(throws: (any Error).self) { try ClaudeCodeProvider.parseDraft(#"{"result":"no"}"#) }
    }
}
