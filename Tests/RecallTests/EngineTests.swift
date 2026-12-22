import Foundation
import GRDB
import Testing

@testable import RecallCore

@Suite struct EngineTests {
    let command = Action.command(CommandAction(steps: [["/usr/bin/true"]]))

    // MARK: Reminders and snoozing

    @Test func reminderFiresOnceThenWaitsForDone() async throws {
        let h = try Harness()
        let task = try h.add("Call the bank", .reminder)
        try await h.tick()
        #expect(await h.notifier.posted.isEmpty)
        try await h.tick(advance: 61)
        try await h.tick(advance: 60)
        #expect(await h.notifier.kinds() == [.reminder])
        #expect(try h.store.task(task.id).isOverdue(at: h.clock.now))
        #expect(await h.notifier.kept == ["reminder.\(task.id)"])
        try h.store.complete(task.id, now: h.clock.now)
        #expect(try h.store.task(task.id).status == .completed)
        try await h.tick()
        #expect(await h.notifier.kept.isEmpty)
    }

    @Test func followUpRepeatsUntilDone() async throws {
        let h = try Harness()
        let task = try h.add("Finish the report", .reminder) {
            $0.options.followUpMinutes = 3 * 1440
        }
        try await h.tick(advance: 60)
        try await h.tick(advance: 86_400)
        #expect(await h.notifier.posted.count == 1)
        try await h.tick(advance: 2 * 86_400)
        try await h.tick(advance: 3 * 86_400)
        #expect(await h.notifier.posted.count == 3)
        try h.store.complete(task.id, now: h.clock.now)
        try await h.tick(advance: 30 * 86_400)
        #expect(await h.notifier.posted.count == 3)
    }

    @Test func snoozeMovesOnlyTheNextNotification() async throws {
        let h = try Harness()
        let schedule = Schedule(
            kind: .every, startAt: date("2026-03-02 10:00"), every: 1, unit: .day,
            timeZone: "Europe/London")
        let task = try h.add("Stretch", .reminder, schedule: schedule) {
            $0.options.followUpMinutes = 60
        }
        try await h.tick(advance: 3600)
        try h.store.snooze(task.id, until: date("2026-03-02 13:00"), by: .user, now: h.clock.now)
        let snoozed = try h.store.task(task.id)
        #expect(snoozed.schedule == schedule)
        #expect(snoozed.nextRunAt == date("2026-03-03 10:00"))
        #expect(!snoozed.isOverdue(at: h.clock.now))
        h.clock.set(date("2026-03-02 12:59"))
        try await h.tick()
        #expect(await h.notifier.posted.count == 1)
        h.clock.set(date("2026-03-02 13:00"))
        try await h.tick()
        #expect(await h.notifier.posted.count == 2)
        #expect(try h.store.task(task.id).nextRunAt == date("2026-03-03 10:00"))
        #expect(try h.store.snoozeHistory(taskID: task.id).count == 1)
    }

    @Test func snoozingPastSeveralOccurrencesFiresOnce() async throws {
        let h = try Harness()
        let task = try h.add(
            "Water plants", .reminder,
            schedule: Schedule(
                kind: .every, startAt: date("2026-03-02 10:00"), every: 1, unit: .day,
                timeZone: "Europe/London"))
        try h.store.snooze(task.id, until: date("2026-03-05 09:00"), by: .user, now: h.clock.now)
        h.clock.set(date("2026-03-05 09:00"))
        try await h.tick()
        #expect(await h.notifier.posted.count == 1)
        #expect(try h.store.task(task.id).nextRunAt == date("2026-03-05 10:00"))
    }

    @Test func snoozeSurvivesReopeningTheDatabase() async throws {
        let h = try Harness()
        let task = try h.add("Snoozed", .reminder)
        try h.store.snooze(
            task.id, until: h.clock.now.addingTimeInterval(7200), by: .user, now: h.clock.now)
        let second = try Harness(
            at: h.clock.now.addingTimeInterval(7200), store: try Store(directory: h.store.directory)
        )
        try await second.tick()
        #expect(await second.notifier.posted.count == 1)
    }

    @Test func doneOnARepeatingTaskKeepsItsSchedule() async throws {
        let h = try Harness()
        let task = try h.add(
            "Review work", .reminder,
            schedule: Schedule(
                kind: .every, startAt: date("2026-03-02 10:00"), every: 1, unit: .week,
                timeZone: "Europe/London"))
        try await h.tick(advance: 3600)
        let done = try h.store.complete(task.id, now: h.clock.now)
        #expect(
            done.status == .active && done.nextRunAt == date("2026-03-09 10:00")
                && done.awaitingSince == nil)
        #expect(
            try h.store.complete(task.id, now: h.clock.now).nextRunAt == date("2026-03-16 10:00"))
        #expect(
            try h.store.complete(task.id, stopRepeating: true, now: h.clock.now).status
                == .completed)
    }

    // MARK: Runs, retries and duplicates

    @Test func oneTimeCommandRunsOnceAndCompletes() async throws {
        let h = try Harness(
            executor: MockExecutor([
                Outcome(status: .succeeded, exitCode: 0, output: ExecutionOutput(stdout: "done\n"))
            ]))
        let task = try h.add { $0.options.notifyOnSuccess = true }
        try await h.tick(advance: 60)
        try await h.tick(advance: 60)
        #expect(h.executor.runs == [task.id])
        #expect(try h.store.task(task.id).status == .completed)
        let execution = try #require(try h.store.executions(taskID: task.id).first)
        #expect(
            execution.status == .succeeded && execution.exitCode == 0
                && execution.scheduledAt == h.clock.now.addingTimeInterval(-60))
        #expect(try h.store.output(execution.id).stdout == "done\n")
        #expect(await h.notifier.posted.map(\.body) == ["done"])
    }

    @Test func failuresRetryWithBackoffThenReport() async throws {
        let h = try Harness(executor: MockExecutor([Outcome(status: .failed, exitCode: 1)]))
        let task = try h.add {
            $0.options.maxRetries = 2
            $0.options.retryDelaySeconds = 10
        }
        try await h.tick(advance: 60)
        #expect(await h.notifier.posted.isEmpty)
        try await h.tick(advance: 9)
        #expect(h.executor.runs.count == 1)
        try await h.tick(advance: 1)
        try await h.tick(advance: 20)
        try await h.tick(advance: 1000)
        #expect(h.executor.runs.count == 3)
        #expect(try h.store.executions(taskID: task.id).map(\.attempt).sorted() == [1, 2, 3])
        #expect(await h.notifier.kinds() == [.result])
        #expect(
            try h.store.task(task.id).status == .active,
            "a failed one-time task stays visible instead of disappearing")
    }

    @Test func twoSchedulersNeverRunTheSameOccurrence() async throws {
        let first = try Harness()
        let second = try Harness(
            executor: MockExecutor(), store: try Store(directory: first.store.directory))
        for index in 0..<20 { try first.add("Task \(index)") }
        try first.store.updateSettings { $0.maxConcurrent = 32 }
        first.clock.advance(60)
        second.clock.advance(60)
        async let a: Void = first.tick()
        async let b: Void = second.tick()
        _ = try await (a, b)
        try await first.tick()
        let runs = first.executor.runs + second.executor.runs
        #expect(runs.count == 20 && Set(runs).count == 20)
    }

    @Test func concurrencyLimitHoldsButNeverDelaysReminders() async throws {
        let h = try Harness(executor: MockExecutor(hold: .milliseconds(80)))
        try h.store.updateSettings { $0.maxConcurrent = 2 }
        for index in 0..<5 { try h.add("Command \(index)") }
        try h.add("Reminder", .reminder)
        h.clock.advance(60)
        try await h.engine.tick()
        #expect(await h.notifier.kinds() == [.reminder])
        await h.engine.drain()
        for _ in 0..<3 { try await h.tick() }
        #expect(h.executor.runs.count == 5 && h.executor.mostAtOnce == 2)
    }

    @Test func aTaskNeverOverlapsItself() async throws {
        let h = try Harness(executor: MockExecutor(hold: .milliseconds(150)))
        let task = try h.add(
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 1, unit: .minute))
        h.clock.advance(60)
        try await h.engine.tick()
        h.clock.advance(60)
        try await h.engine.tick()
        await h.engine.drain()
        #expect(h.executor.runs.count == 1)
        #expect(try h.store.executions(taskID: task.id, statuses: [.skipped]).count == 1)
    }

    @Test func pausingStopsRunsAndResumingDoesNotCatchUp() async throws {
        let h = try Harness()
        let task = try h.add(
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 1, unit: .hour))
        try h.store.pause(task.id)
        try await h.tick(advance: 7200)
        #expect(h.executor.runs.isEmpty)
        try h.store.resume(task.id, now: h.clock.now)
        try await h.tick()
        #expect(h.executor.runs.isEmpty)
        try await h.tick(advance: 60)
        #expect(h.executor.runs.count == 1)
    }

    @Test func globalPauseStillAllowsRunNow() async throws {
        let h = try Harness()
        let task = try h.add()
        try h.store.updateSettings { $0.schedulerPaused = true }
        try await h.tick(advance: 60)
        #expect(h.executor.runs.isEmpty)
        try h.store.runNow(task.id, by: .user, now: h.clock.now)
        try await h.tick()
        #expect(h.executor.runs.count == 1)
        h.clock.advance(1)
        #expect(throws: Never.self) { try h.store.runNow(task.id, by: .user, now: h.clock.now) }
        #expect(throws: RecallError.self) {
            try h.store.runNow(task.id, by: .user, now: h.clock.now)
        }
    }

    @Test func cancellingStopsARunningTask() async throws {
        let h = try Harness(executor: MockExecutor(hold: .seconds(30)))
        let task = try h.add()
        h.clock.advance(60)
        try await h.engine.tick()
        let execution = try #require(
            try h.store.executions(taskID: task.id, statuses: [.running]).first)
        try h.store.cancel(execution.id)
        try await h.engine.tick()
        await h.engine.drain()
        #expect(try h.store.execution(execution.id).status == .cancelled)
    }

    // MARK: Missed runs

    @Test func missedPoliciesForCommands() async throws {
        let h = try Harness()
        var ids: [MissedPolicy: String] = [:]
        for policy in MissedPolicy.allCases {
            ids[policy] = try h.add("\(policy)") {
                $0.options.missedPolicy = policy
                $0.options.missedWindowMinutes = 30
            }.id
        }
        try await h.tick(advance: 3660)
        #expect(h.executor.runs == [ids[.run]!])
        func status(_ policy: MissedPolicy) throws -> ExecutionStatus? {
            try h.store.executions(taskID: ids[policy]!).first?.status
        }
        #expect(
            try status(.skip) == .missed && status(.notify) == .missed
                && status(.withinWindow) == .missed && status(.ask) == .awaitingConfirmation)
        #expect(await Set(h.notifier.kinds()) == [.missed, .confirm])
        let waiting = try #require(try h.store.executions(taskID: ids[.ask]!).first)
        try h.store.confirm(waiting.id, now: h.clock.now)
        try await h.tick()
        #expect(h.executor.runs.count == 2)
    }

    @Test func withinWindowStillRuns() async throws {
        let h = try Harness()
        try h.add {
            $0.options.missedPolicy = .withinWindow
            $0.options.missedWindowMinutes = 30
        }
        try await h.tick(advance: 60 + 20 * 60)
        #expect(h.executor.runs.count == 1)
    }

    @Test func manyMissedOccurrencesBecomeOneRun() async throws {
        let h = try Harness()
        let task = try h.add(
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 1, unit: .hour)
        ) { $0.options.missedPolicy = .run }
        try await h.tick(advance: 3 * 86_400)
        try await h.tick()
        #expect(h.executor.runs.count == 1)
        #expect(try h.store.task(task.id).nextRunAt! > h.clock.now)
    }

    @Test func commandsAskByDefaultAfterSleepAndRemindersDoNot() async throws {
        let h = try Harness()
        try h.add("Destructive")
        try h.add("Reminder", .reminder)
        try await h.tick(advance: 8 * 3600)
        #expect(h.executor.runs.isEmpty)
        #expect(await Set(h.notifier.kinds()) == [.confirm, .reminder])
    }

    // MARK: Crash recovery

    @Test func interruptedCommandIsReportedAndNotRepeated() async throws {
        let h = try Harness()
        let task = try h.add()
        h.clock.advance(60)
        _ = try h.store.enqueueDue(now: h.clock.now)
        let job = try #require(try h.store.claimNext(now: h.clock.now))
        // The process stops here. A new engine opens the same database.
        let next = try Harness(at: h.clock.now, store: try Store(directory: h.store.directory))
        try await next.engine.start(sessionStart: nil)
        try await next.tick()
        #expect(next.executor.runs.isEmpty)
        #expect(try next.store.execution(job.execution.id).status == .interrupted)
        #expect(await next.notifier.kinds() == [.result])
        #expect(try next.store.task(task.id).lastStatus == .interrupted)
    }

    @Test func interruptedReminderIsDeliveredAgain() async throws {
        let h = try Harness()
        try h.add("Important", .reminder)
        h.clock.advance(60)
        _ = try h.store.enqueueDue(now: h.clock.now)
        _ = try h.store.claimNext(now: h.clock.now)
        let next = try Harness(at: h.clock.now, store: h.store)
        try await next.engine.start(sessionStart: nil)
        try await next.tick()
        #expect(await next.notifier.kinds() == [.reminder])
    }

    @Test func orphanedProcessIsEndedOnRecovery() async throws {
        let h = try Harness()
        try h.add()
        h.clock.advance(60)
        _ = try h.store.enqueueDue(now: h.clock.now)
        let job = try #require(try h.store.claimNext(now: h.clock.now))
        let orphan = Process()
        orphan.executableURL = URL(fileURLWithPath: "/bin/sleep")
        orphan.arguments = ["60"]
        try orphan.run()
        try h.store.recordProcess(job.execution.id, pid: orphan.processIdentifier)
        _ = try h.store.recover(now: h.clock.now)
        orphan.waitUntilExit()
        #expect(orphan.terminationReason == .uncaughtSignal)
    }

    // MARK: Triggers and conditions

    @Test func loginFiresOncePerSession() async throws {
        let h = try Harness()
        try h.add(schedule: Schedule(kind: .trigger, trigger: .login))
        let session = date("2026-03-02 08:00")
        try await h.engine.start(sessionStart: session)
        try await h.tick()
        #expect(h.executor.runs.isEmpty, "installing Recall is not a login")
        try await h.engine.start(sessionStart: session.addingTimeInterval(86_400))
        try await h.engine.start(sessionStart: session.addingTimeInterval(86_400))
        try await h.tick()
        #expect(h.executor.runs.count == 1)
    }

    @Test func fileTriggers() async throws {
        let h = try Harness()
        let file = try temporaryFolder().appendingPathComponent("report.csv")
        let appears = try h.add(
            "appears", schedule: Schedule(kind: .trigger, trigger: .fileAppears, path: file.path))
        let changes = try h.add(
            "changes", schedule: Schedule(kind: .trigger, trigger: .fileChanges, path: file.path))
        try await h.tick()
        #expect(h.executor.runs.isEmpty)
        try Data("a".utf8).write(to: file)
        try await h.tick(advance: 1)
        #expect(Set(h.executor.runs) == [appears.id, changes.id])
        try Data("longer".utf8).write(to: file)
        try await h.tick(advance: 1)
        #expect(h.executor.runs.count == 3 && h.executor.runs.last == changes.id)
        try await h.tick(advance: 1)
        #expect(h.executor.runs.count == 3)
    }

    @Test func afterTaskRunsOnlyOnSuccess() async throws {
        let h = try Harness(
            executor: MockExecutor([Outcome(status: .failed), Outcome(status: .succeeded)]))
        let parent = try h.add("parent", in: 86_400 * 30)
        let child = try h.add(
            "child", schedule: Schedule(kind: .trigger, trigger: .afterTask, afterTaskID: parent.id)
        )
        try h.store.runNow(parent.id, by: .user, now: h.clock.now)
        try await h.tick()
        #expect(h.executor.runs == [parent.id])
        try h.store.runNow(parent.id, by: .user, now: h.clock.now.addingTimeInterval(1))
        try await h.tick(advance: 1)
        try await h.tick(advance: 1)
        #expect(h.executor.runs == [parent.id, parent.id, child.id])
    }

    @Test func fileConditionSkipsQuietly() async throws {
        let h = try Harness()
        let file = try temporaryFolder().appendingPathComponent("flag")
        let task = try h.add(
            "Check folder", .reminder,
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 1, unit: .day)
        ) { $0.condition = FileCondition(kind: .exists, path: file.path) }
        try await h.tick(advance: 60)
        #expect(await h.notifier.posted.isEmpty)
        #expect(try h.store.executions(taskID: task.id).first?.status == .skipped)
        try Data().write(to: file)
        try await h.tick(advance: 86_400)
        #expect(await h.notifier.kinds() == [.reminder])
    }

    // MARK: Approval

    @Test func nothingFromClaudeRunsBeforeApproval() async throws {
        let h = try Harness()
        let task = try h.add("Backup", by: .claude)
        #expect(task.needsApproval)
        #expect(throws: RecallError.needsApproval("Backup")) {
            try h.store.runNow(task.id, by: .claude)
        }
        #expect(throws: RecallError.needsApproval("Backup")) {
            try h.store.runNow(task.id, by: .user)
        }
        try await h.tick()
        try await h.tick()
        #expect(await h.notifier.kinds() == [.approval], "asked once, not on every tick")
        try await h.tick(advance: 60)
        #expect(h.executor.runs.isEmpty)
        let waiting = try #require(
            try h.store.executions(taskID: task.id, statuses: [.awaitingConfirmation]).first)
        #expect(throws: RecallError.self) { try h.store.confirm(waiting.id) }
        try h.store.approve(task.id, expectedHash: task.approvalHash)
        try h.store.confirm(waiting.id, now: h.clock.now)
        try await h.tick()
        #expect(h.executor.runs == [task.id])
    }

    @Test func approvalCoversExactlyWhatWasShown() throws {
        let h = try Harness()
        let shown = try h.add("Deploy", by: .claude)
        try h.store.update(shown.id, by: .claude) {
            $0.action = .command(CommandAction(steps: [["/bin/rm", "-rf", "/tmp/x"]]))
        }
        #expect(throws: RecallError.self) {
            try h.store.approve(shown.id, expectedHash: shown.approvalHash)
        }
        #expect(try h.store.task(shown.id).needsApproval)
    }

    @Test func editsByClaudeRevokeApprovalButSchedulingDoesNot() throws {
        let h = try Harness()
        let task = try h.add()
        #expect(!task.needsApproval)
        #expect(
            try !h.store.update(task.id, by: .claude) {
                $0.title = "Renamed"
                $0.schedule = .once(Date().addingTimeInterval(3600))
            }.needsApproval)
        #expect(
            try h.store.update(task.id, by: .claude) { $0.options.missedPolicy = .run }
                .needsApproval)
        #expect(
            try h.store.update(task.id, by: .user) { $0.title = "Edited by the user" }
                .needsApproval, "an unrelated edit in the app must not approve it")
    }

    @Test func aQueuedRunIsNotReplacedByAnUnapprovedEdit() async throws {
        let h = try Harness()
        let task = try h.add()
        try h.store.runNow(task.id, by: .user, now: h.clock.now)
        try h.store.update(task.id, by: .claude) {
            $0.action = .command(CommandAction(steps: [["/bin/echo", "changed"]]))
        }
        try await h.tick()
        #expect(h.executor.runs.isEmpty)
    }

    @Test func confirmEachRunAsksEveryTime() async throws {
        let h = try Harness()
        let task = try h.add { $0.options.confirmEachRun = true }
        try await h.tick(advance: 60)
        #expect(h.executor.runs.isEmpty)
        #expect(await h.notifier.kinds() == [.confirm])
        #expect(try h.store.runNow(task.id, by: .claude).status == .awaitingConfirmation)
    }
}

extension Harness {
    var minuteFromNow: Date { clock.now.addingTimeInterval(60) }
}

/// One test for each problem found in the security review, so none of them can come back unnoticed.
@Suite struct SecurityRegressionTests {
    let evil = Action.command(CommandAction(steps: [["/bin/echo", "evil"]]))

    @Test func aStaleEditorCannotApproveAChangedTask() throws {
        let h = try Harness()
        let opened = try h.add("Pending", evil, by: .claude)
        try h.store.update(opened.id, by: .claude) { $0.action = .reminder }
        #expect(throws: RecallError.self) {
            try h.store.update(opened.id, by: .user, expecting: opened.approvalHash) {
                $0.title = "Fixed"
                $0.action = opened.action
            }
        }
        try h.store.update(opened.id, by: .user) { $0.action = opened.action }
        #expect(
            try h.store.task(opened.id).needsApproval, "without a fingerprint a save never approves"
        )
        let mine = try h.add("Mine")
        #expect(
            try !h.store.update(mine.id, by: .user, expecting: mine.approvalHash) {
                $0.action = evil
            }.needsApproval, "the user's own edit stays approved")
    }

    @Test(arguments: [
        "Bash", "Bash(*)", "Bash(git *)", "Bash(*-*)", "Bash(sh:*)", "bash", "Agent", "Skill",
        "WebFetch", "Write(//etc/**)", "mcp__slack__send", "Bash( )", "Bash()",
    ]) func broadToolRulesAreRejected(_ rule: String) {
        #expect(throws: RecallError.self) {
            try Action.ai(
                AIAction(
                    prompt: "x", workingDirectory: "/tmp", access: .custom, allowedTools: [rule])
            ).validate()
        }
    }

    @Test func exactToolRulesAreAccepted() throws {
        try Action.ai(
            AIAction(
                prompt: "x", workingDirectory: "/tmp", access: .custom,
                allowedTools: ["Read", "Edit", "Bash(git status)", "Bash(npm run test:unit)"])
        ).validate()
    }

    @Test func claudeRunsThatWriteOrBrowseStayOutOfSensitiveFolders() throws {
        for folder in [
            "~", "/", "/Users", "~/Library/LaunchAgents", "~/.ssh", "~/Projects/../.config",
        ] {
            #expect(throws: RecallError.self, "\(folder)") {
                try Action.ai(AIAction(prompt: "x", workingDirectory: folder, access: .editFiles))
                    .validate()
            }
            #expect(throws: RecallError.self, "\(folder)") {
                try Action.ai(AIAction(prompt: "x", workingDirectory: folder, webAccess: true))
                    .validate()
            }
        }
        try Action.ai(AIAction(prompt: "x", workingDirectory: "~")).validate()
        try Action.ai(
            AIAction(
                prompt: "x", workingDirectory: "~/Projects/site", access: .editFiles,
                webAccess: true, outputPath: "~/Documents/summary.md")
        ).validate()
        for output in [
            "~/.zshenv", "~/Library/LaunchAgents/x.plist", "~/Projects/deploy.sh",
            "~/.config/notes.md",
        ] {
            #expect(throws: RecallError.self, "\(output)") {
                try Action.ai(AIAction(prompt: "x", workingDirectory: "/tmp", outputPath: output))
                    .validate()
            }
        }
    }

    @Test func aLinkToASensitiveFolderIsFollowed() throws {
        let link = try temporaryFolder().appendingPathComponent("project")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: FileManager.default.homeDirectoryForCurrentUser)
        #expect(throws: RecallError.self) {
            try Action.ai(AIAction(prompt: "x", workingDirectory: link.path, access: .editFiles))
                .validate()
        }
    }

    @Test func approvalCoversGuardsAndLimits() throws {
        let h = try Harness()
        func revokes(_ edit: (inout RecallTask) -> Void) throws -> Bool {
            let task = try h.add { $0.condition = FileCondition(kind: .exists, path: "/tmp/flag") }
            return try h.store.update(task.id, by: .claude) { edit(&$0) }.needsApproval
        }
        #expect(
            try revokes { $0.condition = nil } && revokes { $0.options.maxRetries = 20 }
                && revokes { $0.options.timeoutSeconds = 86_400 })
        #expect(try !revokes { $0.options.notifyOnSuccess = true })
    }

    @Test func claudeCannotRunPausedOrFinishedWorkByItself() async throws {
        let h = try Harness()
        let paused = try h.add("Paused")
        let finished = try h.add("Finished")
        let active = try h.add("Active")
        try h.store.pause(paused.id)
        try h.store.complete(finished.id)
        #expect(try h.store.runNow(paused.id, by: .claude).status == .awaitingConfirmation)
        #expect(try h.store.runNow(finished.id, by: .claude).status == .awaitingConfirmation)
        #expect(
            try h.store.snooze(
                finished.id, until: h.clock.now.addingTimeInterval(60), by: .claude,
                now: h.clock.now
            ).needsApproval)
        try h.store.updateSettings { $0.schedulerPaused = true }
        #expect(try h.store.runNow(active.id, by: .claude).status == .awaitingConfirmation)
        try await h.tick()
        #expect(h.executor.runs.isEmpty)
        let questions = await h.notifier.posted.filter { $0.kind == .confirm }
        #expect(
            questions.count == 2 && questions.allSatisfy { $0.body.contains("/usr/bin/true") },
            "the question shows what would run")
        try await h.tick()
        #expect(await h.notifier.posted.filter { $0.kind == .confirm }.count == 2, "asked once")
    }

    @Test func tasksCannotTriggerEachOtherForEver() throws {
        let h = try Harness()
        func after(_ id: String) -> Schedule {
            Schedule(kind: .trigger, trigger: .afterTask, afterTaskID: id)
        }
        let a = try h.add("A", .reminder)
        let b = try h.add("B", .reminder, schedule: after(a.id))
        let c = try h.add("C", .reminder, schedule: after(b.id))
        #expect(throws: RecallError.self) {
            try h.store.update(a.id, by: .claude) { $0.schedule = after(c.id) }
        }
        #expect(try h.store.task(a.id).schedule.kind == .once)
    }

    @Test func theApprovalScreenKnowsWhoWroteTheAction() throws {
        let h = try Harness()
        let task = try h.add()
        #expect(task.actionBy == .user)
        #expect(try h.store.update(task.id, by: .claude) { $0.title = "Renamed" }.actionBy == .user)
        #expect(try h.store.update(task.id, by: .claude) { $0.action = evil }.actionBy == .claude)
        #expect(try h.store.duplicate(task.id, now: h.clock.now).actionBy == .claude)
    }

    @Test(arguments: [
        "shortcuts://run-shortcut?name=x", "smb://server/share", "ssh://host", "data:text/html,x",
        "https:", "file:///x",
    ]) func onlyWebAddressesOpen(_ url: String) {
        #expect(throws: RecallError.self) { try Action.openURL(OpenURLAction(url: url)).validate() }
    }

    @Test(arguments: [
        "PATH", "HOME", "DYLD_INSERT_LIBRARIES", "BASH_ENV", "NODE_OPTIONS", "PYTHONPATH",
        "GIT_SSH_COMMAND", "GIT_CONFIG_GLOBAL",
    ]) func variablesThatInjectCodeAreRejected(_ name: String) {
        #expect(throws: RecallError.self) {
            try Action.command(
                CommandAction(
                    steps: [["/bin/ls"]],
                    environment: [EnvironmentVariable(name: name, value: "/tmp")])
            ).validate()
        }
    }

    @Test func relativeProgramsAndHugeInputAreRejected() {
        let soon = Schedule.once(Date().addingTimeInterval(60))
        #expect(throws: RecallError.self) {
            try Action.command(CommandAction(steps: [["./deploy.sh"]])).validate()
        }
        #expect(throws: RecallError.self) {
            try RecallTask(title: "x", tags: Array(repeating: "t", count: 5000), schedule: soon)
                .validate()
        }
        #expect(throws: RecallError.self) {
            try RecallTask(
                title: "x",
                action: .command(
                    CommandAction(shellCommand: String(repeating: "x", count: 300_000))),
                schedule: soon
            ).validate()
        }
        #expect(throws: RecallError.self) {
            try RecallTask(
                title: "x", schedule: soon,
                condition: FileCondition(kind: .exists, path: "relative")
            ).validate()
        }
    }

    @Test func aSecretCutByTheSizeLimitDoesNotLeak() {
        for padding in 0..<40 {
            let buffer = OutputBuffer(limit: 100)
            buffer.append(
                Data(("supersecretvalue" + String(repeating: "x", count: 185 + padding)).utf8))
            #expect(!buffer.text(redacting: ["supersecretvalue"]).contains("value"))
            let live = OutputBuffer(limit: 1000)
            live.append(
                Data(("supersecretvalue" + String(repeating: "x", count: 185 + padding)).utf8))
            #expect(!live.text(redacting: ["supersecretvalue"], last: 100).contains("value"))
        }
    }

    @Test func skippingNeverStopsARunThatHasStarted() async throws {
        let h = try Harness(executor: MockExecutor(hold: .milliseconds(200)))
        let task = try h.add { $0.options.confirmEachRun = true }
        try await h.tick(advance: 60)
        let run = try #require(try h.store.executions(taskID: task.id).first)
        #expect(await h.notifier.kept == ["confirm.\(task.id)"])
        try h.store.confirm(run.id, now: h.clock.now)
        try await h.engine.tick()
        #expect(throws: RecallError.self) { try h.store.skip(run.id) }
        await h.engine.drain()
        #expect(try h.store.execution(run.id).status == .succeeded)
        try await h.tick()
        #expect(await h.notifier.kept.isEmpty, "the question is withdrawn once answered")
    }

    @Test func skippingTheOnlyRunFinishesTheTask() async throws {
        let h = try Harness()
        let task = try h.add { $0.options.confirmEachRun = true }
        try await h.tick(advance: 60)
        try h.store.skip(try #require(try h.store.executions(taskID: task.id).first).id)
        #expect(try h.store.task(task.id).status == .completed)
    }

    @Test func aResultSurvivesALockedDatabase() async throws {
        let h = try Harness(executor: MockExecutor(hold: .milliseconds(100)))
        let task = try h.add()
        h.clock.advance(60)
        try await h.engine.tick()
        let blocker = try DatabaseQueue(path: h.store.databaseURL.path)
        let held = Task.detached {
            try blocker.inTransaction(.immediate) { _ in
                Thread.sleep(forTimeInterval: 0.5)
                return .commit
            }
        }
        await h.engine.drain()
        try await held.value
        #expect(try h.store.executions(taskID: task.id).first?.status == .succeeded)
    }

    @Test func nothingStartsDuringShutdown() async throws {
        let h = try Harness()
        try h.add()
        await h.engine.stop()
        try await h.tick(advance: 60)
        #expect(h.executor.runs.isEmpty)
    }

    @Test func homeFolderArgumentsAreExplainedInsteadOfFailingLater() {
        #expect(throws: RecallError.self) {
            try Action.command(CommandAction(steps: [["/bin/ls", "~/Documents"]])).validate()
        }
    }

    // MARK: Second review

    @Test func aDateBeyondTheYear9999CannotLockTheDatabase() async throws {
        let h = try Harness()
        try h.add(
            "Far", .reminder,
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 10_000, unit: .year))
        let other = try h.add("Normal", .reminder, in: 3600)
        try await h.tick(advance: 60)
        #expect(try h.store.tasks().count == 2)
        try await h.tick(advance: 3600)
        #expect(await h.notifier.posted.map(\.taskID).contains(other.id))
        #expect(throws: RecallError.self) {
            try h.store.snooze(other.id, until: Date(timeIntervalSince1970: 3e11), by: .claude)
        }
        #expect(throws: RecallError.self) {
            try h.add("Start", .reminder, schedule: .once(Date(timeIntervalSince1970: 3e11)))
        }
    }

    @Test func sidewaysPathsToSensitiveFoldersAreFollowed() throws {
        let home = NSHomeDirectory()
        let link = try temporaryFolder().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: home + "/Library")
        for folder in [
            "/System/Volumes/Data", "/System/Volumes", "/System", "/System/Volumes/Data" + home,
            "~/LIBRARY/NewFolder", link.path + "/New", home.uppercased(),
        ] {
            #expect(throws: RecallError.self, "\(folder)") {
                try Action.ai(AIAction(prompt: "x", workingDirectory: folder, access: .editFiles))
                    .validate()
            }
        }
        for output in [
            "~/library/Application Support/New/config.json",
            "/System/Volumes/Data\(home)/.new.json", link.path + "/x.json",
        ] {
            #expect(throws: RecallError.self, "\(output)") {
                try Action.ai(AIAction(prompt: "x", workingDirectory: "/tmp", outputPath: output))
                    .validate()
            }
        }
        try Action.ai(
            AIAction(
                prompt: "x", workingDirectory: "~/Projects/new-site", access: .editFiles,
                outputPath: "~/Library/Mobile Documents/notes/a.md")
        ).validate()
    }

    @Test func aReminderIsNotStuckAfterALockedSave() async throws {
        let h = try Harness()
        let task = try h.add(
            "Hourly", .reminder,
            schedule: Schedule(kind: .every, startAt: h.minuteFromNow, every: 1, unit: .hour))
        for _ in 0..<3 { try await h.tick(advance: 3600) }
        #expect(try h.store.executions(taskID: task.id).allSatisfy { $0.status == .succeeded })
    }

    @Test func shutdownInterruptsAndRetriesInsteadOfBlamingTheUser() async throws {
        let h = try Harness(executor: MockExecutor(hold: .seconds(30)))
        let task = try h.add { $0.options.maxRetries = 1 }
        h.clock.advance(60)
        try await h.engine.tick()
        await h.engine.stop()
        #expect(
            try Set(h.store.executions(taskID: task.id).map(\.status)) == [.interrupted, .queued])
    }

    @Test func claudeCannotUndoAPause() throws {
        let h = try Harness()
        let command = try h.add()
        let reminder = try h.add("R", .reminder)
        try h.store.pause(command.id)
        try h.store.pause(reminder.id)
        #expect(try h.store.resume(command.id, by: .claude, now: h.clock.now).needsApproval)
        #expect(try !h.store.resume(reminder.id, by: .claude, now: h.clock.now).needsApproval)
        try h.store.pause(command.id)
        try h.store.approve(command.id, expectedHash: command.approvalHash)
        #expect(try !h.store.resume(command.id, now: h.clock.now).needsApproval)
    }

    @Test func aRetryMissedDuringSleepFollowsTheMissedPolicy() async throws {
        for (policy, expected) in [
            (MissedPolicy.skip, ExecutionStatus.missed), (.ask, .awaitingConfirmation),
            (.run, .failed),
        ] {
            let h = try Harness(executor: MockExecutor([Outcome(status: .failed)]))
            let task = try h.add {
                $0.options.maxRetries = 1
                $0.options.missedPolicy = policy
            }
            try await h.tick(advance: 60)
            try await h.tick(advance: 3 * 86_400)
            #expect(
                try h.store.executions(taskID: task.id).first { $0.attempt == 2 }?.status
                    == expected, "\(policy)")
        }
    }

    @Test func nothingRunsFromADatabaseThatWasMoved() async throws {
        let h = try Harness()
        try h.add()
        try await h.store.pool.write { try Store.setState($0, "movedTo", "/elsewhere") }
        await #expect(throws: RecallError.self) { try await h.tick(advance: 60) }
        #expect(h.executor.runs.isEmpty)
    }

    // MARK: Apps and rejecting

    @Test func appsAreFoundByNameAndCheckedWhenSaving() throws {
        let store = try temporaryStore()
        let soon = Schedule.once(Date().addingTimeInterval(60))
        func save(_ app: String) throws -> Action {
            try store.create(
                RecallTask(title: app, action: .openApp(OpenAppAction(app: app)), schedule: soon),
                by: .claude
            ).action
        }
        #expect(
            try save("calculator")
                == .openApp(OpenAppAction(app: "/System/Applications/Calculator.app")),
            "the approval shows the real app")
        #expect(
            try save("Activity Monitor")
                == .openApp(
                    OpenAppAction(app: "/System/Applications/Utilities/Activity Monitor.app")))
        #expect(try save("com.apple.Notes") == .openApp(OpenAppAction(app: "com.apple.Notes")))
        for missing in ["No Such App", "/Applications/No Such App.app"] {
            #expect(throws: RecallError.self) { try save(missing) }
        }
    }

    @Test func namesInstalledAppsMentionedInASentence() {
        #expect(AppLocator.mentioned(in: "open activity monitor at 5 PM") == ["Activity Monitor"])
        #expect(
            AppLocator.mentioned(in: "Open Calculator, then TextEdit") == [
                "Calculator", "TextEdit",
            ])
        #expect(
            AppLocator.mentioned(in: "recalculators and call the bank").isEmpty, "whole words only")
    }

    @Test func rejectingDeletesWhatClaudeAddedAndPausesTheRest() throws {
        let h = try Harness()
        let added = try h.add("Added by Claude", evil, by: .claude)
        let mine = try h.add("Mine")
        try h.store.reject(added.id, expectedHash: added.approvalHash)
        #expect(throws: RecallError.notFound(added.id)) { try h.store.task(added.id) }
        let changed = try h.store.update(mine.id, by: .claude) { $0.action = evil }
        #expect(throws: RecallError.self, "only what was on screen can be rejected") {
            try h.store.reject(mine.id, expectedHash: mine.approvalHash)
        }
        try h.store.reject(mine.id, expectedHash: changed.approvalHash)
        #expect(try h.store.task(mine.id).status == .paused)
        let approved = try h.add("Approved")
        #expect(throws: RecallError.self) {
            try h.store.reject(approved.id, expectedHash: approved.approvalHash)
        }
    }

    @Test func asksAgainWhenAnUnapprovedTaskComesDue() async throws {
        let h = try Harness()
        try h.add("Pending", evil, by: .claude)
        try await h.tick()
        try await h.tick()
        #expect(await h.notifier.kinds() == [.approval])
        try await h.tick(advance: 60)
        try await h.tick()
        #expect(await h.notifier.kinds() == [.approval, .approval])
    }
}
