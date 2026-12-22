import Foundation
import GRDB
import Testing

@testable import RecallCore

@Suite struct StoreTests {
    @Test func everyFieldSurvivesARoundTrip() throws {
        let store = try temporaryStore()
        let parent = try store.create(
            RecallTask(title: "Parent", schedule: .once(Date().addingTimeInterval(60))), by: .user)
        let actions: [Action] = [
            .reminder,
            .command(
                CommandAction(
                    steps: [["/bin/echo", "a b", "$HOME"], ["/usr/bin/true"]],
                    workingDirectory: "~/x",
                    environment: [
                        EnvironmentVariable(name: "MODE", value: "1"),
                        EnvironmentVariable(name: "API_KEY", secret: true),
                    ])),
            .command(CommandAction(shellCommand: "ls | wc -l")),
            .script(ScriptAction(path: "~/Scripts/backup.py", arguments: ["--fast"])),
            .ai(
                AIAction(
                    prompt: "Summarise", workingDirectory: "~/Projects",
                    additionalDirectories: ["/tmp"], access: .custom,
                    allowedTools: ["Bash(git status)"], webAccess: true, recallAccess: true,
                    model: "opus", outputPath: "~/out.md")),
            .openApp(OpenAppAction(app: "com.apple.Notes")),
            .openURL(OpenURLAction(url: "https://example.com")),
            .file(FileAction(operation: .copy, path: "/a", destination: "/b")),
        ]
        for action in actions {
            var task = RecallTask(
                title: "Ünïcode 🎯", notes: "Line 1\nLine 2", category: "Work", tags: ["b", "a"],
                action: action,
                schedule: Schedule(
                    kind: .trigger, endAt: date("2030-01-01 00:00"), trigger: .afterTask,
                    afterTaskID: parent.id),
                condition: FileCondition(kind: .missing, path: "~/flag"),
                options: TaskOptions(maxRetries: 3, missedPolicy: .withinWindow, followUpMinutes: 5)
            )
            let saved = try store.create(task, by: .user)
            task.tags.sort()
            #expect(
                saved.title == task.title && saved.notes == task.notes
                    && saved.category == task.category && saved.tags == task.tags)
            #expect(
                saved.action == action && saved.schedule == task.schedule
                    && saved.condition == task.condition && saved.options == task.options)
        }
        #expect(try store.categories() == ["Work"])
    }

    @Test func clearingOptionalFieldsIsSaved() throws {
        let store = try temporaryStore()
        let task = try store.create(
            RecallTask(
                title: "A", category: "Work", tags: ["x"],
                schedule: Schedule(
                    kind: .every, startAt: Date(), endAt: Date().addingTimeInterval(1e6)),
                condition: FileCondition(kind: .exists, path: "/x"),
                options: TaskOptions(followUpMinutes: 5)), by: .user)
        let edited = try store.update(task.id, by: .user) {
            $0.category = nil
            $0.tags = []
            $0.condition = nil
            $0.options.followUpMinutes = nil
            $0.schedule.endAt = nil
        }
        #expect(
            edited.category == nil && edited.tags.isEmpty && edited.condition == nil
                && edited.options.followUpMinutes == nil && edited.schedule.endAt == nil)
    }

    @Test func rejectsBadInput() throws {
        let store = try temporaryStore()
        let soon = Schedule.once(Date().addingTimeInterval(60))
        func rejects(_ task: RecallTask, _ comment: Comment) {
            #expect(throws: RecallError.self, comment) { try store.create(task, by: .user) }
        }
        rejects(RecallTask(title: "  ", schedule: soon), "blank title")
        rejects(
            RecallTask(title: "Past", schedule: .once(Date().addingTimeInterval(-3600))),
            "past date")
        rejects(
            RecallTask(title: "Empty", action: .command(CommandAction()), schedule: soon),
            "no command")
        rejects(
            RecallTask(
                title: "Both",
                action: .command(CommandAction(steps: [["/bin/ls"]], shellCommand: "ls")),
                schedule: soon), "two commands")
        rejects(
            RecallTask(
                title: "Relative", action: .script(ScriptAction(path: "backup.sh")), schedule: soon),
            "relative path")
        rejects(
            RecallTask(
                title: "Shell",
                action: .command(CommandAction(shellCommand: "x", shell: "/tmp/evil")),
                schedule: soon), "unknown shell")
        rejects(
            RecallTask(
                title: "Secret",
                action: .command(
                    CommandAction(
                        steps: [["/bin/ls"]],
                        environment: [EnvironmentVariable(name: "GITHUB_TOKEN", value: "abc")])),
                schedule: soon), "plaintext secret")
        rejects(
            RecallTask(
                title: "Bash",
                action: .ai(
                    AIAction(
                        prompt: "x", workingDirectory: "~", access: .custom, allowedTools: ["Bash"])
                ), schedule: soon), "unrestricted Bash")
        rejects(
            RecallTask(
                title: "Bash",
                action: .ai(
                    AIAction(
                        prompt: "x", workingDirectory: "~", access: .custom,
                        allowedTools: ["Bash(*)"])), schedule: soon), "wildcard Bash")
        rejects(
            RecallTask(
                title: "Flag",
                action: .ai(
                    AIAction(
                        prompt: "x", workingDirectory: "~", model: "--dangerously-skip-permissions")
                ), schedule: soon), "option as a model name")
        rejects(
            RecallTask(
                title: "URL", action: .openURL(OpenURLAction(url: "file:///Applications/Evil.app")),
                schedule: soon), "file URL")
    }

    @Test func migrationsAreRepeatableAndBuildTheFullSchema() throws {
        let folder = try temporaryFolder()
        let first = try Store(directory: folder)
        let task = try first.create(
            RecallTask(title: "Kept", schedule: .once(Date().addingTimeInterval(60))), by: .user)
        let second = try Store(directory: folder)
        #expect(try second.task(task.id).title == "Kept")
        let tables = try second.pool.read {
            try Set(String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        }
        #expect(
            tables.isSuperset(of: [
                "tasks", "schedules", "task_actions", "executions", "execution_logs",
                "snooze_history", "task_dependencies", "categories", "tags", "task_tags",
                "application_settings",
            ]))
        #expect(
            try second.pool.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") } == "wal")
        #expect(try second.pool.read { try Bool.fetchOne($0, sql: "PRAGMA foreign_keys") } == true)
        let mode =
            try FileManager.default.attributesOfItem(atPath: second.databaseURL.path)[
                .posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func deletingKeepsHistoryAndRemovesDependants() async throws {
        let h = try Harness()
        let task = try h.add()
        let child = try h.add(
            "child", schedule: Schedule(kind: .trigger, trigger: .afterTask, afterTaskID: task.id))
        try await h.tick(advance: 60)
        try h.store.delete(task.id)
        #expect(throws: RecallError.notFound(task.id)) { try h.store.task(task.id) }
        #expect(try h.store.executions(taskID: task.id).count == 1)
        #expect(try h.store.task(child.id).schedule.afterTaskID == nil)
    }

    @Test func searchCoversTextCommandsAndOutput() async throws {
        let h = try Harness(
            executor: MockExecutor([
                Outcome(status: .succeeded, output: ExecutionOutput(stdout: "needle_in_output"))
            ]))
        let task = try h.add(
            "Nightly", .command(CommandAction(steps: [["/usr/bin/rsync", "100%"]]))
        ) {
            $0.tags = ["infra"]
            $0.category = "Ops"
        }
        try h.add("Other", .reminder)
        try await h.tick(advance: 60)
        for query in ["night", "rsync", "infra", "ops", "needle_in", "100%"] {
            #expect(try h.store.search(query).map(\.id) == [task.id], "\(query)")
        }
        #expect(try h.store.search("needleXin").isEmpty, "_ is not a wildcard")
        #expect(try h.store.executions(search: "needle_in").count == 1)
    }

    @Test func waitsForALockedDatabase() async throws {
        let store = try temporaryStore()
        let blocker = try DatabaseQueue(path: store.databaseURL.path)
        let held = Task.detached {
            try blocker.inTransaction(.immediate) { _ in
                Thread.sleep(forTimeInterval: 0.4)
                return .commit
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(throws: Never.self) {
            try store.create(
                RecallTask(title: "Patient", schedule: .once(Date().addingTimeInterval(60))),
                by: .user)
        }
        try await held.value
    }

    @Test func backupAndRestore() throws {
        let store = try temporaryStore()
        let file = try temporaryFolder().appendingPathComponent("backup.sqlite")
        let kept = try store.create(
            RecallTask(
                title: "Kept", action: .command(CommandAction(steps: [["/bin/ls"]])),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        try store.backup(to: file)
        try store.backup(to: file)
        try store.delete(kept.id)
        try store.restore(from: file)
        #expect(try store.task(kept.id).title == "Kept")
        #expect(try store.task(kept.id).needsApproval, "restored commands must be approved again")
        #expect(throws: (any Error).self) {
            try store.restore(from: URL(fileURLWithPath: "/etc/hosts"))
        }
        #expect(try store.tasks().count == 1)
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: file.deletingLastPathComponent().path) == ["backup.sqlite"],
            "no hidden files are left behind")
    }

    /// Each edit makes a backup that must be refused without changing anything.
    @Test(arguments: [
        "CREATE TRIGGER t AFTER UPDATE ON tasks BEGIN UPDATE tasks SET approvedHash = 'x'; END",
        "CREATE UNIQUE INDEX extra ON tasks((1)) WHERE approvedHash IS NULL",
        "UPDATE task_actions SET config = '{\"type\":\"unknown\"}'",
        "UPDATE schedules SET weekdays = '[99]', unit = 'week', kind = 'every', startAt = '2026-01-01 00:00:00.000'",
        "DROP TABLE snooze_history",
        "UPDATE schedules SET kind = 'every', \"trigger\" = 'afterTask', every = 9223372036854775807, unit = 'week', weekdays = '[1]'",
        "UPDATE schedules SET \"trigger\" = 'afterTask', weekdays = '[0]'",
        "UPDATE task_actions SET config = x'FFFE'",
        "UPDATE tasks SET createdAt = -1e300",
    ]) func hostileBackupsChangeNothing(_ sql: String) throws {
        let store = try temporaryStore()
        let file = try temporaryFolder().appendingPathComponent("backup.sqlite")
        try store.create(
            RecallTask(
                title: "In the backup",
                action: .command(CommandAction(steps: [["/usr/bin/touch", "/tmp/x"]])),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        try store.backup(to: file)
        let hostile = try DatabaseQueue(path: file.path)
        try hostile.write { try $0.execute(sql: sql) }
        try hostile.close()
        let other = try temporaryStore()
        let mine = try other.create(
            RecallTask(
                title: "Mine", action: .command(CommandAction(steps: [["/bin/ls"]])),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        #expect(throws: (any Error).self) { try other.restore(from: file) }
        #expect(try other.tasks().map(\.id) == [mine.id] && !other.task(mine.id).needsApproval)
    }

    @Test func restoreKeepsThisMacsProgramLocationsAndSurvivesBadNumbers() throws {
        let store = try temporaryStore()
        let file = try temporaryFolder().appendingPathComponent("backup.sqlite")
        let other = try temporaryStore()
        try store.updateSettings {
            $0.commandPath = "/tmp/planted"
            $0.claudePath = "/tmp/planted/claude"
            $0.logRetentionDays = 7
        }
        try store.pool.write {
            try $0.execute(
                sql:
                    "UPDATE application_settings SET value = json_set(value, '$.maxLogMegabytes', 9000000000000000000) WHERE key = 'settings'"
            )
        }
        try store.backup(to: file)
        try other.restore(from: file)
        let settings = try other.settings()
        #expect(
            settings.commandPath == AppSettings().commandPath && settings.claudePath.isEmpty
                && settings.logRetentionDays == 7 && settings.maxLogMegabytes == 100_000)
        #expect(throws: Never.self) { try other.prune() }
    }

    @Test func restoreRecomputesDueTimesAndNeverFollowsLinks() async throws {
        let store = try temporaryStore()
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("backup.sqlite")
        let link = folder.appendingPathComponent("link.sqlite")
        let task = try store.create(
            RecallTask(
                title: "Paused", action: .command(CommandAction(steps: [["/bin/ls"]])),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        try store.pause(task.id)
        try await store.pool.write {
            try $0.execute(sql: "UPDATE tasks SET dueAt = '2000-01-01 00:00:00.000'")
        }
        try store.backup(to: file)
        let before = try Data(contentsOf: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let other = try temporaryStore()
        try other.restore(from: link)
        #expect(try Data(contentsOf: file) == before, "the chosen file is only read")
        #expect(
            try await other.pool.read { try String.fetchOne($0, sql: "SELECT dueAt FROM tasks") }
                == nil)
        #expect(
            FileManager.default.fileExists(
                atPath: other.directory.appendingPathComponent("before-restore.sqlite").path))
    }

    /// Restoring in a test once removed the real background agent from the developer's Mac.
    @Test func aTestDatabaseNeverControlsTheRealScheduler() throws {
        #expect(try !temporaryStore().belongsToInstalledRunner)
    }

    @Test func noticesWhenItsFileWasDeletedOrReplaced() throws {
        let store = try temporaryStore()
        #expect(store.isOnDisk)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: store.databaseURL.path + suffix)
        }
        #expect(!store.isOnDisk)
        let replacement = try Store(directory: store.directory)
        #expect(!store.isOnDisk && replacement.isOnDisk)
    }

    @Test func backupsDoNotContainDeletedText() throws {
        let store = try temporaryStore()
        let file = try temporaryFolder().appendingPathComponent("backup.sqlite")
        let task = try store.create(
            RecallTask(
                title: "Private", notes: String(repeating: "DELETED-TEXT ", count: 3000),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        try store.delete(task.id)
        try store.backup(to: file)
        #expect(try Data(contentsOf: file).range(of: Data("DELETED-TEXT".utf8)) == nil)
        #expect(
            try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
                == 0o600)
    }

    @Test func refusesAFolderOthersCanChange() throws {
        let folder = try temporaryFolder()
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: folder.path)
        #expect(throws: RecallError.self) { try Store(directory: folder) }
    }

    @Test func movingTheDataFolder() throws {
        let home = try temporaryFolder()
        let target = try temporaryFolder().appendingPathComponent("Recall")
        setenv("RECALL_HOME", home.path, 1)
        defer { unsetenv("RECALL_HOME") }
        try #require(Config.home.path == home.path, "never touch the real configuration")
        let store = try Store.open()
        let task = try store.create(
            RecallTask(
                title: "Moves along", action: .command(CommandAction(steps: [["/bin/ls"]])),
                schedule: .once(Date().addingTimeInterval(600))), by: .user)
        try store.relocate(to: target)
        let moved = try Store.open()
        #expect(moved.directory.path == target.path)
        #expect(
            try !moved.task(task.id).needsApproval, "moving is not restoring, so approvals stay")
        #expect(throws: RecallError.self, "the old copy must not open") {
            try Store(directory: home)
        }
        #expect(throws: RecallError.self, "never overwrite an existing database") {
            try moved.relocate(to: home)
        }
        try FileManager.default.moveItem(at: target, to: target.appendingPathExtension("away"))
        #expect(throws: RecallError.self, "a missing folder is an error, not a fresh start") {
            try Store.open()
        }
        try Data("{".utf8).write(to: home.appendingPathComponent("config.json"))
        #expect(throws: RecallError.self, "so is a damaged configuration") { try Store.open() }
    }

    @Test func logsArePruned() async throws {
        let h = try Harness(
            executor: MockExecutor([
                Outcome(
                    status: .succeeded,
                    output: ExecutionOutput(stdout: String(repeating: "x", count: 700_000)))
            ]))
        try h.store.updateSettings {
            $0.maxLogMegabytes = 1
            $0.logRetentionDays = 30
        }
        let task = try h.add(in: 86_400 * 400)
        for _ in 0..<3 {
            try h.store.runNow(task.id, by: .user, now: h.clock.now)
            try await h.tick()
            h.clock.advance(1)
        }
        try h.store.prune(now: h.clock.now)
        let outputs = try h.store.executions(taskID: task.id).map {
            try h.store.output($0.id).stdout.count
        }
        #expect(outputs == [700_000, 0, 0])
        try h.store.prune(now: h.clock.now.addingTimeInterval(31 * 86_400))
        #expect(try h.store.executions(taskID: task.id).isEmpty)
    }

    @Test func otherProcessesAreToldAboutChanges() async throws {
        let store = try temporaryStore()
        let (changes, signal) = AsyncStream.makeStream(of: Void.self)
        store.signal.observe(on: .global()) { signal.yield() }
        try Store(directory: store.directory).create(
            RecallTask(title: "New", schedule: .once(Date().addingTimeInterval(60))), by: .claude)
        for await _ in changes { break }
    }
}
