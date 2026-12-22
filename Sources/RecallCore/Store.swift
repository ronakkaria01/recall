import Foundation
import GRDB

extension Schedule: FetchableRecord, EncodableRecord {}
extension TaskOptions: FetchableRecord, EncodableRecord {}
extension Execution: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "executions"
}

/// The columns of `tasks` that are not schedule or option columns.
private struct TaskRow: Codable, FetchableRecord, EncodableRecord {
    var id: String, title: String, notes: String, type: TaskType, categoryID: Int64?,
        status: TaskStatus, createdBy: Actor, createdAt: Date, updatedAt: Date
    var nextRunAt: Date?, snoozedUntil: Date?, followUpAt: Date?, awaitingSince: Date?,
        dueAt: Date?, lastRunAt: Date?, lastStatus: ExecutionStatus?
    var approvedHash: String?, actionBy: Actor, conditionKind: FileCondition.Kind?,
        conditionPath: String?
}

public struct SnoozeRecord: Codable, Equatable, Sendable, FetchableRecord {
    public var snoozedAt: Date
    public var snoozedUntil: Date
    public var snoozedBy: Actor
}

extension Store {
    // MARK: Reading

    static func load(
        _ db: Database, where condition: String = "1", _ arguments: StatementArguments = [],
        order: String = "t.dueAt IS NULL, t.dueAt, t.updatedAt DESC"
    ) throws -> [RecallTask] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.*, s.*, a.config, c.name AS categoryName, d.dependsOnTaskID AS afterTaskID,
                    (SELECT json_group_array(name) FROM (SELECT g.name FROM task_tags tt JOIN tags g ON g.id = tt.tagID WHERE tt.taskID = t.id ORDER BY g.name)) AS tagNames
                FROM tasks t JOIN schedules s ON s.taskID = t.id JOIN task_actions a ON a.taskID = t.id LEFT JOIN categories c ON c.id = t.categoryID LEFT JOIN task_dependencies d ON d.taskID = t.id
                WHERE \(condition) ORDER BY \(order)
                """, arguments: arguments)
        return try rows.map { row in
            let columns = try TaskRow(row: row)
            var task = RecallTask(
                title: columns.title, notes: columns.notes, category: row["categoryName"],
                tags: try JSONDecoder().decode(
                    [String].self, from: Data((row["tagNames"] as String).utf8)),
                action: try JSONDecoder().decode(
                    Action.self, from: Data((row["config"] as String).utf8)),
                schedule: try Schedule(row: row),
                condition: columns.conditionKind.flatMap { kind in
                    columns.conditionPath.map { FileCondition(kind: kind, path: $0) }
                }, options: try TaskOptions(row: row))
            task.id = columns.id
            task.status = columns.status
            task.createdBy = columns.createdBy
            task.createdAt = columns.createdAt
            task.updatedAt = columns.updatedAt
            task.nextRunAt = columns.nextRunAt
            task.snoozedUntil = columns.snoozedUntil
            task.followUpAt = columns.followUpAt
            task.awaitingSince = columns.awaitingSince
            task.lastRunAt = columns.lastRunAt
            task.lastStatus = columns.lastStatus
            task.approvedHash = columns.approvedHash
            task.actionBy = columns.actionBy
            return task
        }
    }

    static func find(_ db: Database, _ id: String) throws -> RecallTask {
        guard let task = try load(db, where: "t.id = ?", [id]).first else {
            throw RecallError.notFound(id)
        }
        return task
    }

    public func tasks() throws -> [RecallTask] { try pool.read { try Self.load($0) } }

    public func task(_ id: String) throws -> RecallTask { try pool.read { try Self.find($0, id) } }

    /// Matches titles, descriptions, categories, tags, commands, prompts and captured output.
    // shortcut: LIKE scans every log, fine up to the default 200 MB log cap. Move to FTS5 if search becomes slow.
    public func search(_ text: String) throws -> [RecallTask] {
        let pattern = Self.pattern(text)
        return try pool.read { db in
            try Self.load(
                db,
                where: """
                    t.title LIKE :q ESCAPE '\\' OR t.notes LIKE :q ESCAPE '\\' OR c.name LIKE :q ESCAPE '\\' OR a.config LIKE :q ESCAPE '\\'
                    OR EXISTS (SELECT 1 FROM task_tags tt JOIN tags g ON g.id = tt.tagID WHERE tt.taskID = t.id AND g.name LIKE :q ESCAPE '\\')
                    OR EXISTS (SELECT 1 FROM executions e JOIN execution_logs l ON l.executionID = e.id WHERE e.taskID = t.id AND l.content LIKE :q ESCAPE '\\')
                    """, ["q": pattern])
        }
    }

    private static func pattern(_ text: String) -> String {
        "%"
            + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
                of: "%", with: "\\%"
            ).replacingOccurrences(of: "_", with: "\\_") + "%"
    }

    public func categories() throws -> [String] {
        try pool.read {
            try String.fetchAll(
                $0,
                sql:
                    "SELECT DISTINCT c.name FROM categories c JOIN tasks t ON t.categoryID = c.id ORDER BY c.name"
            )
        }
    }

    public func snoozeHistory(taskID: String) throws -> [SnoozeRecord] {
        try pool.read {
            try SnoozeRecord.fetchAll(
                $0,
                sql:
                    "SELECT snoozedAt, snoozedUntil, snoozedBy FROM snooze_history WHERE taskID = ? ORDER BY id DESC LIMIT 50",
                arguments: [taskID])
        }
    }

    public func executions(
        taskID: String? = nil, statuses: [ExecutionStatus] = [], search: String = "",
        limit: Int = 200
    ) throws -> [Execution] {
        var conditions = ["1"]
        var arguments: [DatabaseValueConvertible] = []
        if let taskID {
            conditions.append("taskID = ?")
            arguments.append(taskID)
        }
        if !statuses.isEmpty {
            conditions.append("status IN (\(statuses.map { _ in "?" }.joined(separator: ",")))")
            arguments += statuses.map(\.rawValue)
        }
        if !search.isEmpty {
            conditions.append(
                "(taskTitle LIKE ? ESCAPE '\\' OR error LIKE ? ESCAPE '\\' OR EXISTS (SELECT 1 FROM execution_logs l WHERE l.executionID = executions.id AND l.content LIKE ? ESCAPE '\\'))"
            )
            arguments += Array(repeating: Self.pattern(search), count: 3)
        }
        let sql =
            "SELECT * FROM executions WHERE \(conditions.joined(separator: " AND ")) ORDER BY COALESCE(startedAt, runAfter) DESC, rowid DESC LIMIT \(limit)"
        let values = StatementArguments(arguments.map(\.databaseValue))
        return try pool.read { try Execution.fetchAll($0, sql: sql, arguments: values) }
    }

    public func execution(_ id: String) throws -> Execution {
        guard let execution = try pool.read({ try Execution.fetchOne($0, key: id) }) else {
            throw RecallError.notFound(id)
        }
        return execution
    }

    public func output(_ executionID: String) throws -> ExecutionOutput {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT stream, content FROM execution_logs WHERE executionID = ?",
                arguments: [executionID])
            var output = ExecutionOutput()
            for row in rows {
                if row["stream"] == "stdout" {
                    output.stdout = row["content"]
                } else {
                    output.stderr = row["content"]
                }
            }
            return output
        }
    }

    public func status(now: Date = Date()) throws -> SchedulerStatus {
        let endOfDay = Calendar.current.startOfDay(for: now).addingTimeInterval(86_400)
        return try pool.read { db in
            let active = try Self.load(
                db, where: "t.status = 'active' AND (t.dueAt < ? OR t.awaitingSince IS NOT NULL)",
                [endOfDay])
            let heartbeat = try Self.state(db, "heartbeat").flatMap(Double.init).map(
                Date.init(timeIntervalSince1970:))
            let pid = try Self.state(db, "runnerPID").flatMap(Int32.init) ?? 0
            return SchedulerStatus(
                running: pid > 0 && kill(pid, 0) == 0
                    && heartbeat.map { now.timeIntervalSince($0) < 180 } == true,
                paused: try Self.settings(db).schedulerPaused, lastHeartbeat: heartbeat,
                runningTasks: try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM executions WHERE status = 'running'") ?? 0,
                overdue: active.filter { $0.isOverdue(at: now) }.count,
                dueToday: active.filter {
                    !$0.isOverdue(at: now) && ($0.dueAt ?? .distantFuture) < endOfDay
                }.count,
                nextDueAt: try Date.fetchOne(
                    db, sql: "SELECT MIN(dueAt) FROM tasks WHERE status = 'active' AND dueAt >= ?",
                    arguments: [now]),
                notificationsAllowed: try Self.state(db, "notificationsAllowed").map { $0 == "1" })
        }
    }

    /// Only the runner can ask macOS about its own notifications, so it leaves the answer here for the app and for Claude.
    public func recordNotificationsAllowed(_ allowed: Bool) throws {
        let value = allowed ? "1" : "0"
        guard try pool.read({ try Self.state($0, "notificationsAllowed") }) != value else { return }
        try write { try Self.setState($0, "notificationsAllowed", value) }
    }

    // MARK: Writing

    private static func upsert(
        _ db: Database, _ table: String, key: String, _ values: [String: DatabaseValue]
    ) throws {
        let columns = values.keys.sorted()
        let updates = columns.filter { $0 != key }.map { "\"\($0)\" = excluded.\"\($0)\"" }.joined(
            separator: ", ")
        try db.execute(
            sql:
                "INSERT INTO \(table) (\(columns.map { "\"\($0)\"" }.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", "))) ON CONFLICT (\(key)) DO UPDATE SET \(updates)",
            arguments: StatementArguments(columns.map { values[$0]! }))
    }

    static func save(_ db: Database, _ task: RecallTask) throws {
        var categoryID: Int64?
        if let category = task.category?.trimmingCharacters(in: .whitespaces), !category.isEmpty {
            try db.execute(
                sql: "INSERT OR IGNORE INTO categories (name) VALUES (?)", arguments: [category])
            categoryID = try Int64.fetchOne(
                db, sql: "SELECT id FROM categories WHERE name = ?", arguments: [category])
        }
        let row = TaskRow(
            id: task.id, title: task.title, notes: task.notes, type: task.type,
            categoryID: categoryID, status: task.status, createdBy: task.createdBy,
            createdAt: task.createdAt, updatedAt: task.updatedAt, nextRunAt: task.nextRunAt,
            snoozedUntil: task.snoozedUntil, followUpAt: task.followUpAt,
            awaitingSince: task.awaitingSince, dueAt: task.dueAt, lastRunAt: task.lastRunAt,
            lastStatus: task.lastStatus, approvedHash: task.approvedHash, actionBy: task.actionBy,
            conditionKind: task.condition?.kind, conditionPath: task.condition?.path)
        try upsert(
            db, "tasks", key: "id",
            row.databaseDictionary.merging(task.options.databaseDictionary) { a, _ in a })

        var schedule = try task.schedule.databaseDictionary
        schedule["afterTaskID"] = nil
        schedule["taskID"] = task.id.databaseValue
        try upsert(db, "schedules", key: "taskID", schedule)
        try upsert(
            db, "task_actions", key: "taskID",
            [
                "taskID": task.id.databaseValue,
                "config": String(decoding: JSONEncoder().encode(task.action), as: UTF8.self)
                    .databaseValue,
            ])

        try db.execute(sql: "DELETE FROM task_dependencies WHERE taskID = ?", arguments: [task.id])
        if task.schedule.trigger == .afterTask, let parent = task.schedule.afterTaskID {
            guard
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM tasks WHERE id = ?)", arguments: [parent]
                ) == true
            else { throw RecallError.notFound(parent) }
            try db.execute(
                sql: "INSERT INTO task_dependencies (taskID, dependsOnTaskID) VALUES (?, ?)",
                arguments: [task.id, parent])
            // Two tasks that each run after the other would never stop.
            var ancestor: String? = parent
            while let current = ancestor {
                guard current != task.id else {
                    throw RecallError.invalid("These tasks would trigger each other for ever.")
                }
                ancestor = try String.fetchOne(
                    db, sql: "SELECT dependsOnTaskID FROM task_dependencies WHERE taskID = ?",
                    arguments: [current])
            }
        }
        try db.execute(sql: "DELETE FROM task_tags WHERE taskID = ?", arguments: [task.id])
        for tag in Set(task.tags.map { $0.trimmingCharacters(in: .whitespaces) }) where !tag.isEmpty
        {
            try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag])
            try db.execute(
                sql:
                    "INSERT OR IGNORE INTO task_tags (taskID, tagID) SELECT ?, id FROM tags WHERE name = ?",
                arguments: [task.id, tag])
        }
    }

    /// Points a task at its first run and clears any state left over from an earlier schedule.
    private static func start(_ task: inout RecallTask, now: Date) throws {
        task.nextRunAt =
            task.schedule.kind == .once
            ? task.schedule.next(after: now.addingTimeInterval(-60))
            : task.schedule.next(after: now)
        guard task.nextRunAt != nil || task.schedule.kind == .trigger else {
            throw RecallError.invalid("That schedule has no future runs. Choose a time after now.")
        }
        task.snoozedUntil = nil
        task.followUpAt = nil
        task.awaitingSince = nil
        if task.status == .completed { task.status = .active }
    }

    /// Saving in the app counts as approval, because the user just wrote what will run. Tasks from Claude start unapproved.
    @discardableResult
    public func create(_ draft: RecallTask, by actor: Actor, now: Date = Date()) throws
        -> RecallTask
    {
        try draft.validate()
        var task = draft
        task.action = try draft.action.resolvingApp()
        task.createdBy = actor
        task.actionBy = actor
        task.createdAt = now
        task.updatedAt = now
        task.approvedHash = actor == .user && task.type != .reminder ? task.approvalHash : nil
        try Self.start(&task, now: now)
        return try write { [task] db in
            guard
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM tasks WHERE id = ?)",
                    arguments: [task.id]) == false
            else { throw RecallError.conflict("That task already exists.") }
            try Self.save(db, task)
            return try Self.find(db, task.id)
        }
    }

    @discardableResult
    func change(
        _ id: String, now: Date = Date(), _ body: (Database, inout RecallTask) throws -> Void
    ) throws -> RecallTask {
        try write { db in
            var task = try Self.find(db, id)
            try body(db, &task)
            task.updatedAt = now
            try Self.save(db, task)
            return try Self.find(db, id)
        }
    }

    /// Edits keep an approval only when the user made them and had already approved the task. An edit by Claude to anything that runs needs approving again.
    /// The editor passes the fingerprint of the task it opened as `expecting`. Without it a save never approves, and if Claude changed the task in the meantime the save is refused.
    @discardableResult
    public func update(
        _ id: String, by actor: Actor, expecting: String? = nil, now: Date = Date(),
        _ edit: (inout RecallTask) throws -> Void
    ) throws -> RecallTask {
        try change(id, now: now) { db, task in
            let before = task
            if let expecting, expecting != before.approvalHash {
                throw RecallError.conflict(
                    "This task changed while you were editing it. Close the editor, check the new version, and edit it again."
                )
            }
            try edit(&task)
            task.id = before.id
            task.createdBy = before.createdBy
            task.createdAt = before.createdAt
            task.approvedHash = before.approvedHash
            try task.validate()
            if task.action != before.action { task.action = try task.action.resolvingApp() }
            if task.schedule != before.schedule { try Self.start(&task, now: now) }
            if actor == .user, expecting != nil, !before.needsApproval, task.type != .reminder {
                task.approvedHash = task.approvalHash
            }
            if actor == .claude { Self.requireNewApprovalIfRevived(&task, from: before) }
            task.actionBy = task.approvalHash == before.approvalHash ? before.actionBy : actor
            if task.approvalHash != before.approvalHash {
                try Self.cancelPending(db, taskID: id, now: now)
            }
        }
    }

    /// A finished or paused task was stopped on purpose. Claude can bring it back, but not have it run again by itself.
    private static func requireNewApprovalIfRevived(
        _ task: inout RecallTask, from before: RecallTask
    ) {
        if before.status != .active, task.status == .active { task.approvedHash = nil }
    }

    /// `expectedHash` is the fingerprint of what was on screen, so a change made behind the user's back cannot be approved by accident.
    @discardableResult
    public func approve(_ id: String, expectedHash: String) throws -> RecallTask {
        try change(id) { _, task in
            // Rules may have become stricter since the task was saved, or it may come from a backup.
            try task.action.validate()
            guard task.approvalHash == expectedHash else {
                throw RecallError.conflict(
                    "This task changed while you were looking at it. Check it again before approving."
                )
            }
            task.approvedHash = expectedHash
        }
    }

    /// The user's "no" to an approval. Refused if the task is no longer what was on screen, like `approve`.
    public func reject(_ id: String, expectedHash: String) throws {
        try write { db in
            var task = try Self.find(db, id)
            guard task.needsApproval, task.approvalHash == expectedHash else {
                throw RecallError.conflict(
                    "This task changed while you were looking at it. Check it again.")
            }
            try Self.cancelPending(db, taskID: id, now: Date())
            if task.rejectingDeletes {
                try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [id])
            } else {
                task.status = .paused
                task.updatedAt = Date()
                try Self.save(db, task)
            }
        }
    }

    public func delete(_ id: String) throws {
        try write { db in
            _ = try Self.find(db, id)
            try Self.cancelPending(db, taskID: id, now: Date())
            try db.execute(
                sql:
                    "UPDATE executions SET cancelRequested = 1 WHERE taskID = ? AND status = 'running'",
                arguments: [id])
            try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [id])
        }
    }

    /// Marks the current occurrence done. A repeating task carries on with its next occurrence unless `stopRepeating` is set.
    @discardableResult
    public func complete(_ id: String, stopRepeating: Bool = false, now: Date = Date()) throws
        -> RecallTask
    {
        try change(id, now: now) { db, task in
            let wasPending = task.awaitingSince != nil || task.snoozedUntil != nil
            task.awaitingSince = nil
            task.followUpAt = nil
            task.snoozedUntil = nil
            if stopRepeating || !task.schedule.isRecurring {
                task.status = .completed
            } else if let next = task.nextRunAt, !wasPending || next <= now {
                // Finished ahead of time, so skip the occurrence that was coming up.
                task.nextRunAt = task.schedule.next(after: max(next, now))
                if task.nextRunAt == nil { task.status = .completed }
            } else if task.nextRunAt == nil, task.schedule.kind != .trigger {
                task.status = .completed
            }
            try Self.cancelPending(db, taskID: id, now: now)
        }
    }

    /// Only `snoozedUntil` changes. The schedule and its next occurrence stay as they are.
    @discardableResult
    public func snooze(_ id: String, until: Date, by actor: Actor, now: Date = Date()) throws
        -> RecallTask
    {
        guard until > now, until.isStorable else {
            throw RecallError.invalid("Snooze to a time in the future.")
        }
        return try change(id, now: now) { db, task in
            let before = task
            defer { if actor == .claude { Self.requireNewApprovalIfRevived(&task, from: before) } }
            task.snoozedUntil = until
            task.followUpAt = nil
            if task.status == .completed { task.status = .active }
            try Self.cancelPending(db, taskID: id, now: now)
            try db.execute(
                sql:
                    "INSERT INTO snooze_history (taskID, snoozedAt, snoozedUntil, snoozedBy) VALUES (?, ?, ?, ?)",
                arguments: [id, now, until, actor.rawValue])
        }
    }

    @discardableResult
    public func pause(_ id: String) throws -> RecallTask {
        try change(id) { db, task in
            guard task.status == .active else {
                throw RecallError.conflict("Only an active task can be paused.")
            }
            task.status = .paused
            try Self.cancelPending(db, taskID: id, now: Date())
        }
    }

    /// Occurrences that passed while paused are not treated as missed.
    @discardableResult
    public func resume(_ id: String, by actor: Actor = .user, now: Date = Date()) throws
        -> RecallTask
    {
        try change(id, now: now) { _, task in
            let before = task
            defer { if actor == .claude { Self.requireNewApprovalIfRevived(&task, from: before) } }
            guard task.status == .paused else {
                throw RecallError.conflict("This task is not paused.")
            }
            task.status = .active
            if task.schedule.isRecurring { task.nextRunAt = task.schedule.next(after: now) }
        }
    }

    @discardableResult
    public func duplicate(_ id: String, now: Date = Date()) throws -> RecallTask {
        let original = try task(id)
        var copy = RecallTask(
            title: "\(original.title) copy", notes: original.notes, category: original.category,
            tags: original.tags, action: original.action, schedule: original.schedule,
            condition: original.condition, options: original.options)
        copy.approvedHash = original.approvedHash
        copy.createdBy = original.createdBy
        copy.actionBy = original.actionBy
        // A one-time task whose moment has passed starts from tomorrow at the same time instead of failing.
        if copy.schedule.kind == .once, let start = copy.schedule.startAt, start <= now {
            copy.schedule.startAt = Snooze.tomorrow.date(from: now)
        }
        copy.createdAt = now
        copy.updatedAt = now
        try Self.start(&copy, now: now)
        return try write { [copy] db in
            try Self.save(db, copy)
            return try Self.find(db, copy.id)
        }
    }
}
