import Foundation
import GRDB

/// Something the user should be told about.
public struct RecallNotification: Equatable, Sendable {
    public enum Kind: String, Sendable { case reminder, result, confirm, approval, missed }
    public var kind: Kind
    public var taskID: String
    public var executionID: String?
    public var title: String
    public var body: String

    /// One identifier per task and kind, so a repeated reminder replaces the old one instead of piling up.
    public var id: String { Self.id(kind, taskID) }
    static func id(_ kind: Kind, _ taskID: String) -> String { "\(kind.rawValue).\(taskID)" }
}

public struct Job: Sendable {
    public var execution: Execution
    public var task: RecallTask
    public var settings: AppSettings
}

public struct Outcome: Equatable, Sendable {
    public var status: ExecutionStatus
    public var exitCode: Int?
    public var error: String?
    public var output: ExecutionOutput

    public init(
        status: ExecutionStatus, exitCode: Int? = nil, error: String? = nil,
        output: ExecutionOutput = ExecutionOutput()
    ) {
        self.status = status
        self.exitCode = exitCode
        self.error = error
        self.output = output
    }
}

/// Every state change the scheduler makes is one SQLite write transaction. Writers are serialised by SQLite, so two processes can never claim the same occurrence.
extension Store {
    static func cancelPending(_ db: Database, taskID: String, now: Date) throws {
        try db.execute(
            sql:
                "UPDATE executions SET status = 'cancelled', endedAt = ? WHERE taskID = ? AND status IN ('queued', 'awaitingConfirmation')",
            arguments: [now, taskID])
    }

    private static func insert(
        _ db: Database, _ task: RecallTask, trigger: String, by actor: Actor = .user,
        scheduledAt: Date, runAfter: Date, status: ExecutionStatus, attempt: Int = 1,
        error: String? = nil, now: Date
    ) throws -> Execution? {
        let execution = Execution(
            id: UUID().uuidString.lowercased(), taskID: task.id, taskTitle: task.title,
            taskType: task.type, trigger: trigger, requestedBy: actor, scheduledAt: scheduledAt,
            runAfter: runAfter, startedAt: nil, endedAt: status.isFinished ? now : nil,
            status: status, exitCode: nil, error: error, attempt: attempt, pid: nil,
            cancelRequested: false)
        // The unique (task, occurrence, trigger, attempt) index is the last line of defence against running something twice.
        try execution.insert(db, onConflict: .ignore)
        return db.changesCount == 1 ? execution : nil
    }

    /// A task never overlaps itself.
    private static func hasUnfinishedRun(_ db: Database, _ taskID: String) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql:
                "SELECT EXISTS (SELECT 1 FROM executions WHERE taskID = ? AND status IN ('queued', 'running'))",
            arguments: [taskID]) == true
    }

    /// Queues one run, or records why it did not happen.
    private static func enqueue(
        _ db: Database, _ task: inout RecallTask, trigger: String, by actor: Actor = .user,
        scheduledAt: Date, conditionHolds: Bool, late: Bool, now: Date
    ) throws -> RecallNotification? {
        var status = ExecutionStatus.queued
        var error: String?
        if !conditionHolds {
            status = .skipped
            error = "The file condition was not met."
        } else if try hasUnfinishedRun(db, task.id) {
            status = .skipped
            error = "The previous run had not finished."
        } else if late, trigger != "followUp" {
            switch task.options.missedPolicy {
            case .run: break
            case .skip: status = .missed
            case .withinWindow:
                if now.timeIntervalSince(scheduledAt) > Double(task.options.missedWindowMinutes)
                    * 60
                {
                    status = .missed
                }
            // A reminder is itself a notification, so asking about it would only add a step.
            case .notify: if task.type != .reminder { status = .missed }
            case .ask: if task.type != .reminder { status = .awaitingConfirmation }
            }
            if status == .missed {
                error =
                    "The Mac was asleep, off, or the scheduler was paused at the scheduled time."
            }
        }
        if status == .queued, task.needsApproval || task.options.confirmEachRun {
            status = .awaitingConfirmation
        }
        if status == .awaitingConfirmation {
            // An older question nobody answered is replaced by this one.
            try db.execute(
                sql:
                    "UPDATE executions SET status = 'skipped', endedAt = ?, error = 'Not confirmed before the next run.' WHERE taskID = ? AND status = 'awaitingConfirmation'",
                arguments: [now, task.id])
        }
        guard
            let execution = try insert(
                db, task, trigger: trigger, by: actor, scheduledAt: scheduledAt, runAfter: now,
                status: status, error: error, now: now)
        else { return nil }
        if status.isFinished {
            task.lastStatus = status
            settle(&task, status, at: scheduledAt)
        }
        guard status == .missed, task.options.missedPolicy != .skip else { return nil }
        return RecallNotification(
            kind: .missed, taskID: task.id, executionID: execution.id,
            title: "Missed: \(task.title)",
            body:
                "This was due \(scheduledAt.formatted(date: .abbreviated, time: .shortened)) and did not run."
        )
    }

    private static func approvalRequest(_ task: RecallTask) -> RecallNotification {
        RecallNotification(
            kind: .approval, taskID: task.id, executionID: nil, title: "Approve \"\(task.title)\"?",
            body:
                "\(task.actionBy == .claude ? "Claude wrote this. " : "")It will not run until you review it: \(task.action.summary.prefix(120))"
        )
    }

    /// Decides what a one-time task becomes once its only run is over.
    private static func settle(
        _ task: inout RecallTask, _ status: ExecutionStatus, at scheduledAt: Date
    ) {
        if status == .missed, task.awaitingSince == nil { task.awaitingSince = scheduledAt }
        guard task.type != .reminder || status == .skipped, task.schedule.kind != .trigger,
            task.nextRunAt == nil, task.snoozedUntil == nil, task.status == .active
        else { return }
        if status == .succeeded || status == .skipped { task.status = .completed }
    }

    /// Step 1 of a tick: turn every due occurrence into an execution row and move the task on to its next one. Several missed occurrences collapse into a single run.
    func enqueueDue(now: Date) throws -> [RecallNotification] {
        // Conditions touch the file system, which can be slow, so they are checked before taking the write lock.
        let conditions = Dictionary(
            try pool.read { db in
                try Self.settings(db).schedulerPaused
                    ? [] : try Self.load(db, where: "t.dueAt <= ?", [now])
            }.map { ($0.id, $0.condition?.holds ?? true) }
        ) { $1 }
        guard !conditions.isEmpty else { return [] }
        return try write { db in
            let settings = try Self.settings(db)
            guard !settings.schedulerPaused else { return [] }
            var notifications: [RecallNotification] = []
            for var task in try Self.load(db, where: "t.dueAt <= ?", [now]) {
                guard let dueAt = task.dueAt, let conditionHolds = conditions[task.id] else {
                    continue
                }
                let trigger =
                    task.snoozedUntil != nil
                    ? "snooze" : (task.nextRunAt ?? .distantFuture) <= now ? "schedule" : "followUp"
                task.snoozedUntil = nil
                task.followUpAt = nil
                if task.schedule.kind == .once {
                    task.nextRunAt = nil
                } else if let next = task.nextRunAt, next <= now {
                    task.nextRunAt = task.schedule.next(after: now)
                }
                let late = now.timeIntervalSince(dueAt) > Double(settings.missedGraceSeconds)
                if let notification = try Self.enqueue(
                    db, &task, trigger: trigger, scheduledAt: dueAt, conditionHolds: conditionHolds,
                    late: late, now: now)
                {
                    notifications.append(notification)
                }
                try Self.save(db, task)
            }
            return notifications
        }
    }

    /// Queues every active task that listens for `trigger`.
    func fire(_ trigger: Trigger, now: Date) throws -> [RecallNotification] {
        try fire(
            trigger,
            ids: try pool.read { db in
                try Self.settings(db).schedulerPaused
                    ? []
                    : try String.fetchAll(
                        db, sql: "SELECT taskID FROM schedules WHERE \"trigger\" = ?",
                        arguments: [trigger.rawValue])
            }, now: now)
    }

    private func fire(_ trigger: Trigger, ids: [String], now: Date) throws -> [RecallNotification] {
        guard !ids.isEmpty else { return [] }
        return try write { db in try ids.compactMap { try Self.fire(db, trigger, id: $0, now: now) }
        }
    }

    private static func fire(_ db: Database, _ trigger: Trigger, id: String, now: Date) throws
        -> RecallNotification?
    {
        guard
            var task = try load(
                db, where: "t.id = ? AND t.status = 'active' AND t.snoozedUntil IS NULL", [id]
            ).first
        else { return nil }
        let notification = try enqueue(
            db, &task, trigger: trigger.rawValue, scheduledAt: now,
            conditionHolds: task.condition?.holds ?? true, late: false, now: now)
        try save(db, task)
        return notification
    }

    /// Fires login tasks once per login session. A runner restart inside the same session does nothing.
    func handleLogin(sessionStart: Date?, now: Date) throws -> [RecallNotification] {
        guard let sessionStart else { return [] }
        let value = String(Int(sessionStart.timeIntervalSince1970))
        let previous = try write { db in
            let previous = try Self.state(db, "loginSession")
            try Self.setState(db, "loginSession", value)
            return previous
        }
        return previous == nil || previous == value ? [] : try fire(.login, now: now)
    }

    public func watchedPaths() throws -> Set<String> {
        try pool.read {
            Set(
                try String.fetchAll(
                    $0,
                    sql:
                        "SELECT s.path FROM schedules s JOIN tasks t ON t.id = s.taskID WHERE t.status = 'active' AND s.\"trigger\" IN ('fileAppears', 'fileChanges') AND s.path IS NOT NULL"
                ).map(\.expandingTilde))
        }
    }

    /// Compares each watched path with its saved state. The state is in SQLite, so changes made while the runner was not running are still noticed.
    func checkFileTriggers(now: Date) throws -> [RecallNotification] {
        struct Watch: Decodable, FetchableRecord {
            var taskID: String, trigger: Trigger, path: String, watchState: String?
        }
        let watches = try pool.read { db in
            try Self.settings(db).schedulerPaused
                ? []
                : try Watch.fetchAll(
                    db,
                    sql:
                        "SELECT s.taskID, s.\"trigger\", s.path, s.watchState FROM schedules s JOIN tasks t ON t.id = s.taskID WHERE t.status = 'active' AND s.\"trigger\" IN ('fileAppears', 'fileChanges') AND s.path IS NOT NULL"
                )
        }
        let changed = watches.compactMap { watch -> (Watch, String)? in
            let state = Self.fingerprint(watch.path)
            return state == watch.watchState ? nil : (watch, state)
        }
        guard !changed.isEmpty else { return [] }
        return try write { db in
            try changed.compactMap { watch, state in
                try db.execute(
                    sql: "UPDATE schedules SET watchState = ? WHERE taskID = ?",
                    arguments: [state, watch.taskID])
                // The first look only records what is there already.
                guard let before = watch.watchState, state != "missing",
                    watch.trigger == .fileChanges || before == "missing"
                else { return nil }
                return try Self.fire(db, watch.trigger, id: watch.taskID, now: now)
            }
        }
    }

    public static func fingerprint(_ path: String) -> String {
        var info = stat()
        guard stat(path.expandingTilde, &info) == 0 else { return "missing" }
        return
            "\(info.st_ino).\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }

    /// Tells the user, once each, about actions waiting for approval and runs waiting for an answer. Also returns every task that still needs approval, for `openQuestions`, because finding them means loading and hashing each one.
    func pendingQuestions(now: Date) throws -> (
        notifications: [RecallNotification], unapproved: [String]
    ) {
        func unapproved(_ db: Database) throws -> [RecallTask] {
            try Self.load(db, where: "t.type <> 'reminder' AND t.status <> 'completed'").filter(
                \.needsApproval)
        }
        func notAsked(_ db: Database, _ task: RecallTask) throws -> Bool {
            try String.fetchOne(
                db, sql: "SELECT approvalNotifiedHash FROM tasks WHERE id = ?", arguments: [task.id]
            ) != task.approvalHash
        }
        func runs(_ db: Database) throws -> [Execution] {
            try Execution.fetchAll(
                db,
                sql: "SELECT * FROM executions WHERE status = 'awaitingConfirmation' AND NOT asked")
        }
        let (waiting, anythingNew) = try pool.read { db in
            let tasks = try unapproved(db)
            return (
                tasks.map(\.id), try tasks.contains { try notAsked(db, $0) } || !runs(db).isEmpty
            )
        }
        guard anythingNew else { return ([], waiting) }
        return try pool.write { db in
            var notifications: [RecallNotification] = []
            for execution in try runs(db) {
                try db.execute(
                    sql: "UPDATE executions SET asked = 1 WHERE id = ?", arguments: [execution.id])
                guard let task = try Self.load(db, where: "t.id = ?", [execution.taskID]).first
                else { continue }
                if task.needsApproval {
                    // Asked once already when it was added. Now it is due and still cannot run, so ask again.
                    try db.execute(
                        sql: "UPDATE tasks SET approvalNotifiedHash = ? WHERE id = ?",
                        arguments: [task.approvalHash, task.id])
                    notifications.append(Self.approvalRequest(task))
                    continue
                }
                let late =
                    now.timeIntervalSince(execution.scheduledAt) > 60
                    ? "Was due \(execution.scheduledAt.formatted(date: .abbreviated, time: .shortened)). "
                    : ""
                notifications.append(
                    RecallNotification(
                        kind: .confirm, taskID: task.id, executionID: execution.id,
                        title: "Run \"\(task.title)\"?",
                        body: "\(late)\(task.action.summary.prefix(160))"))
            }
            // Read again inside the transaction, so a task added since the check above is not left out.
            let tasks = try unapproved(db)
            for task in tasks where try notAsked(db, task) {
                try db.execute(
                    sql: "UPDATE tasks SET approvalNotifiedHash = ? WHERE id = ?",
                    arguments: [task.approvalHash, task.id])
                notifications.append(Self.approvalRequest(task))
            }
            return (notifications, tasks.map(\.id))
        }
    }

    /// Step 2 of a tick: move one queued execution to running and commit that before any work starts.
    func claimNext(now: Date) throws -> Job? {
        // Most ticks have nothing to claim, so look without taking the write lock first.
        guard
            try pool.read({
                try Bool.fetchOne(
                    $0,
                    sql:
                        "SELECT EXISTS (SELECT 1 FROM executions WHERE status = 'queued' AND runAfter <= ?)",
                    arguments: [now])
            }) == true
        else { return nil }
        return try write { db in
            let settings = try Self.settings(db)
            while true {
                // Reminders ignore the concurrency limit, so long commands never hold them up. Manual runs work while the scheduler is paused.
                guard
                    var execution = try Execution.fetchOne(
                        db,
                        sql: """
                            SELECT * FROM executions e WHERE status = 'queued' AND runAfter <= ? AND (? OR "trigger" = 'manual')
                            AND (taskType = 'reminder' OR (SELECT COUNT(*) FROM executions WHERE status = 'running' AND taskType <> 'reminder') < ?)
                            AND NOT EXISTS (SELECT 1 FROM executions r WHERE r.taskID = e.taskID AND r.status = 'running') ORDER BY runAfter, rowid LIMIT 1
                            """,
                        arguments: [now, !settings.schedulerPaused, settings.maxConcurrent])
                else { return nil }
                guard let task = try Self.load(db, where: "t.id = ?", [execution.taskID]).first
                else {
                    try db.execute(
                        sql: "UPDATE executions SET status = 'cancelled', endedAt = ? WHERE id = ?",
                        arguments: [now, execution.id])
                    continue
                }
                // Checked again here, inside the transaction that starts the run, so nothing unapproved can slip through.
                if task.needsApproval {
                    try db.execute(
                        sql: "UPDATE executions SET status = 'awaitingConfirmation' WHERE id = ?",
                        arguments: [execution.id])
                    continue
                }
                // A retry that was due while the Mac slept is a missed run like any other.
                let options = task.options
                let inWindow =
                    options.missedPolicy == .withinWindow
                    && now.timeIntervalSince(execution.scheduledAt) <= Double(
                        options.missedWindowMinutes) * 60
                if execution.attempt > 1, execution.trigger != "manual",
                    now.timeIntervalSince(execution.runAfter) > Double(settings.missedGraceSeconds),
                    options.missedPolicy != .run, !inWindow
                {
                    let skip = options.missedPolicy == .skip
                    try db.execute(
                        sql:
                            "UPDATE executions SET status = ?, endedAt = ?, error = 'The Mac was asleep or off when this retry was due.' WHERE id = ?",
                        arguments: [
                            skip ? "missed" : "awaitingConfirmation", skip ? now : nil,
                            execution.id,
                        ])
                    continue
                }
                execution.status = .running
                execution.startedAt = now
                try execution.update(db, columns: ["status", "startedAt"])
                return Job(execution: execution, task: task, settings: settings)
            }
        }
    }

    func recordProcess(_ executionID: String, pid: Int32) throws {
        try pool.write {
            try $0.execute(
                sql: "UPDATE executions SET pid = ?, pidStartedAt = ? WHERE id = ?",
                arguments: [pid, ProcessInspector.startTime(pid), executionID])
        }
    }

    func saveOutput(_ executionID: String, _ output: ExecutionOutput) throws {
        try write { try Self.saveOutput($0, executionID, output) }
    }

    private static func saveOutput(_ db: Database, _ executionID: String, _ output: ExecutionOutput)
        throws
    {
        for (stream, content) in [("stdout", output.stdout), ("stderr", output.stderr)]
        where !content.isEmpty {
            try db.execute(
                sql:
                    "INSERT INTO execution_logs (executionID, stream, content) VALUES (?, ?, ?) ON CONFLICT (executionID, stream) DO UPDATE SET content = excluded.content",
                arguments: [executionID, stream, content])
        }
    }

    /// Step 3: record the result, then schedule a retry, follow-up or dependent tasks in the same transaction.
    func finish(_ executionID: String, _ outcome: Outcome, now: Date) throws -> [RecallNotification]
    {
        try write { db in
            guard var execution = try Execution.fetchOne(db, key: executionID),
                execution.status == .running
            else { return [] }
            execution.status = outcome.status
            execution.endedAt = now
            execution.exitCode = outcome.exitCode
            execution.error = outcome.error
            execution.pid = nil
            try execution.update(db)
            try Self.saveOutput(db, executionID, outcome.output)
            guard var task = try Self.load(db, where: "t.id = ?", [execution.taskID]).first else {
                return []
            }
            task.lastRunAt = execution.startedAt
            task.lastStatus = outcome.status
            var notifications: [RecallNotification] = []

            if task.type == .reminder, outcome.status == .succeeded, task.status == .active {
                task.awaitingSince = task.awaitingSince ?? execution.scheduledAt
                task.followUpAt = task.options.followUpMinutes.map {
                    now.addingTimeInterval(Double($0) * 60)
                }
            }
            if outcome.status.isFailure, execution.attempt <= task.options.maxRetries,
                task.status == .active
            {
                let delay = min(
                    Double(task.options.retryDelaySeconds) * pow(2, Double(execution.attempt - 1)),
                    86_400)
                _ = try Self.insert(
                    db, task, trigger: execution.trigger, by: execution.requestedBy,
                    scheduledAt: execution.scheduledAt, runAfter: now.addingTimeInterval(delay),
                    status: .queued, attempt: execution.attempt + 1, now: now)
            } else {
                Self.settle(&task, outcome.status, at: execution.scheduledAt)
                if task.type != .reminder, task.options.notify {
                    let lastLine = { (text: String) in
                        text.split(separator: "\n").last.map { String($0.prefix(200)) }
                    }
                    if outcome.status == .succeeded, task.options.notifyOnSuccess {
                        notifications.append(
                            RecallNotification(
                                kind: .result, taskID: task.id, executionID: executionID,
                                title: "Finished: \(task.title)",
                                body: task.type == .ai
                                    ? String(outcome.output.stdout.prefix(200))
                                    : lastLine(outcome.output.stdout) ?? "Completed successfully."))
                    } else if outcome.status.isFailure, task.options.notifyOnFailure {
                        notifications.append(
                            RecallNotification(
                                kind: .result, taskID: task.id, executionID: executionID,
                                title: "Failed: \(task.title)",
                                body: outcome.error ?? lastLine(outcome.output.stderr)
                                    ?? "Exit code \(outcome.exitCode ?? -1)."))
                    }
                }
            }
            try Self.save(db, task)
            if outcome.status == .succeeded, try !Self.settings(db).schedulerPaused {
                for id in try String.fetchAll(
                    db,
                    sql:
                        "SELECT d.taskID FROM task_dependencies d JOIN schedules s ON s.taskID = d.taskID WHERE d.dependsOnTaskID = ? AND s.\"trigger\" = 'afterTask'",
                    arguments: [task.id])
                {
                    if let notification = try Self.fire(db, .afterTask, id: id, now: now) {
                        notifications.append(notification)
                    }
                }
            }
            return notifications
        }
    }

    /// Cleans up after a crash. Work that was cut off is never silently run again, unless the task allows retries.
    func recover(now: Date) throws -> [RecallNotification] {
        let orphans = try pool.read {
            try Row.fetchAll(
                $0,
                sql:
                    "SELECT id, taskType, pid, pidStartedAt FROM executions WHERE status = 'running'"
            )
        }
        return try orphans.flatMap { row -> [RecallNotification] in
            if let pid: Int32 = row["pid"], let started: Double = row["pidStartedAt"],
                ProcessInspector.startTime(pid) == started
            {
                ProcessInspector.terminateGroup(pid)
            }
            // Showing a reminder twice is harmless and losing one is not, so an interrupted reminder is delivered again.
            if row["taskType"] == TaskType.reminder.rawValue {
                try write {
                    try $0.execute(
                        sql:
                            "UPDATE executions SET status = 'queued', startedAt = NULL WHERE id = ?",
                        arguments: [row["id"] as String])
                }
                return []
            }
            return try finish(
                row["id"],
                Outcome(
                    status: .interrupted,
                    error: "Recall stopped while this was running, so it was ended."), now: now)
        }
    }

    // MARK: Controls used by the app, notifications and Claude

    @discardableResult
    public func runNow(_ id: String, by actor: Actor, now: Date = Date()) throws -> Execution {
        try write { db in
            let task = try Self.find(db, id)
            guard !task.needsApproval else { throw RecallError.needsApproval(task.title) }
            guard try !Self.hasUnfinishedRun(db, id) else {
                throw RecallError.conflict("'\(task.title)' is already running or queued.")
            }
            // Claude's request is only a request when the user wants to be asked, or has paused or finished this work.
            let ask =
                try actor == .claude && task.type != .reminder
                && (task.options.confirmEachRun || task.status != .active
                    || Self.settings(db).schedulerPaused)
            guard
                let execution = try Self.insert(
                    db, task, trigger: "manual", by: actor, scheduledAt: now, runAfter: now,
                    status: ask ? .awaitingConfirmation : .queued, now: now)
            else { throw RecallError.conflict("'\(task.title)' is already queued.") }
            return execution
        }
    }

    /// The user's answer to "Run it now?".
    public func confirm(_ executionID: String, now: Date = Date()) throws {
        try write { db in
            guard let execution = try Execution.fetchOne(db, key: executionID) else {
                throw RecallError.notFound(executionID)
            }
            guard execution.status == .awaitingConfirmation else {
                throw RecallError.conflict("That run is no longer waiting.")
            }
            let task = try Self.find(db, execution.taskID)
            guard !task.needsApproval else { throw RecallError.needsApproval(task.title) }
            try db.execute(
                sql:
                    "UPDATE executions SET status = 'queued', runAfter = ?, \"trigger\" = 'manual' WHERE id = ?",
                arguments: [now, executionID])
        }
    }

    /// Stops a run in any unfinished state. The runner ends a live process within a moment.
    public func cancel(_ executionID: String, now: Date = Date()) throws {
        try write { db in
            guard let execution = try Execution.fetchOne(db, key: executionID) else {
                throw RecallError.notFound(executionID)
            }
            switch execution.status {
            case .running:
                try db.execute(
                    sql: "UPDATE executions SET cancelRequested = 1 WHERE id = ?",
                    arguments: [executionID])
            case .queued, .awaitingConfirmation:
                try db.execute(
                    sql: "UPDATE executions SET status = 'cancelled', endedAt = ? WHERE id = ?",
                    arguments: [now, executionID])
            default: throw RecallError.conflict("That run has already finished.")
            }
        }
    }

    /// The user's "no" to "Run it now?". Does nothing to a run that has already started, because the question may be an old notification.
    public func skip(_ executionID: String, now: Date = Date()) throws {
        try write { db in
            guard let execution = try Execution.fetchOne(db, key: executionID),
                execution.status == .awaitingConfirmation
            else { throw RecallError.conflict("That run is no longer waiting.") }
            try db.execute(
                sql:
                    "UPDATE executions SET status = 'skipped', endedAt = ?, error = 'Skipped by you.' WHERE id = ?",
                arguments: [now, executionID])
            guard var task = try Self.load(db, where: "t.id = ?", [execution.taskID]).first else {
                return
            }
            task.lastStatus = .skipped
            Self.settle(&task, .skipped, at: execution.scheduledAt)
            try Self.save(db, task)
        }
    }

    func cancelRequests() throws -> [String] {
        try pool.read {
            try String.fetchAll(
                $0, sql: "SELECT id FROM executions WHERE status = 'running' AND cancelRequested")
        }
    }

    /// Identifiers of the notifications that still ask something of the user. The rest can be withdrawn.
    func openQuestions(unapproved: [String]) throws -> Set<String> {
        try pool.read { db in
            let reminders = try String.fetchAll(
                db,
                sql:
                    "SELECT id FROM tasks WHERE status = 'active' AND awaitingSince IS NOT NULL AND snoozedUntil IS NULL"
            ).map { RecallNotification.id(.reminder, $0) }
            let runs = try String.fetchAll(
                db, sql: "SELECT taskID FROM executions WHERE status = 'awaitingConfirmation'"
            ).map { RecallNotification.id(.confirm, $0) }
            return Set(reminders + runs + unapproved.map { RecallNotification.id(.approval, $0) })
        }
    }

    func heartbeat(now: Date) throws {
        try pool.write { db in
            try Self.setState(db, "heartbeat", String(now.timeIntervalSince1970))
            try Self.setState(db, "runnerPID", String(getpid()))
        }
    }

    /// The next moment anything is due, or nil if only a change can create work.
    func nextWake() throws -> Date? {
        try pool.read { db in
            let paused = try Self.settings(db).schedulerPaused
            return [
                paused ? nil : try Date.fetchOne(db, sql: "SELECT MIN(dueAt) FROM tasks"),
                try Date.fetchOne(
                    db,
                    sql:
                        "SELECT MIN(runAfter) FROM executions WHERE status = 'queued' AND (? OR \"trigger\" = 'manual')",
                    arguments: [!paused]),
            ].compactMap { $0 }.min()
        }
    }

    /// Applies the log age and size limits, oldest first.
    public func prune(now: Date = Date()) throws {
        try pool.write { db in
            let settings = try Self.settings(db)
            let cutoff = now.addingTimeInterval(-Double(settings.logRetentionDays) * 86_400)
            try db.execute(sql: "DELETE FROM executions WHERE endedAt < ?", arguments: [cutoff])
            try db.execute(
                sql: "DELETE FROM snooze_history WHERE snoozedAt < ?", arguments: [cutoff])
            try db.execute(
                sql:
                    "DELETE FROM execution_logs WHERE id IN (SELECT id FROM (SELECT id, SUM(LENGTH(CAST(content AS BLOB))) OVER (ORDER BY id DESC) AS total FROM execution_logs) WHERE total > ?)",
                arguments: [settings.maxLogMegabytes * 1_048_576])
            try db.execute(
                sql:
                    "DELETE FROM categories WHERE id NOT IN (SELECT categoryID FROM tasks WHERE categoryID IS NOT NULL)"
            )
            try db.execute(sql: "DELETE FROM tags WHERE id NOT IN (SELECT tagID FROM task_tags)")
        }
    }
}
