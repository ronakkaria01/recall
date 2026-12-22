import Darwin
import Foundation
import GRDB

/// SQLite is the single source of truth. The app, the background runner and the MCP server each open their own `Store` on the same file, and WAL plus a busy timeout keeps them safe together.
public final class Store: Sendable {
    public let directory: URL
    public let signal: ChangeSignal
    let pool: DatabasePool

    private let inode: UInt64?

    public var databaseURL: URL { directory.appendingPathComponent("recall.sqlite") }

    /// False once the file was deleted or replaced, for example by a reinstall. Writing to the old one would appear to work and then be lost.
    public var isOnDisk: Bool { Self.inode(databaseURL.path) == inode }

    private static func inode(_ path: String) -> UInt64? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_ino : nil
    }

    /// Opens the user's real database, honouring `config.json` and `RECALL_HOME`.
    public static func open() throws -> Store {
        let folder = try Config.dataDirectory()
        // A chosen folder can be missing for a while, for example on a drive that is not mounted yet. Starting an empty database there would look like losing everything.
        guard
            folder == Config.home
                || FileManager.default.fileExists(
                    atPath: folder.appendingPathComponent("recall.sqlite").path)
        else {
            throw RecallError.conflict(
                "Recall's data folder \(folder.path) is not available. Reconnect the drive or wait for it to sync, then try again."
            )
        }
        return try Store(directory: folder)
    }

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        // Someone who can replace files in this folder could replace the approved commands.
        var info = stat()
        guard stat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0
        else {
            throw RecallError.conflict(
                "The folder \(directory.path) can be changed by other users of this Mac, so Recall will not keep its data there."
            )
        }
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        configuration.foreignKeysEnabled = true
        let path = directory.appendingPathComponent("recall.sqlite").path
        // Create the file privately before SQLite does, so it is never readable by other users. SQLite gives the WAL files the same mode.
        let created = Darwin.open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if created >= 0 { close(created) } else { chmod(path, 0o600) }
        inode = Self.inode(path)
        pool = try DatabasePool(path: path, configuration: configuration)
        signal = ChangeSignal(path: path)
        try Self.migrator.migrate(pool)
        if let moved = try pool.read({ try Self.state($0, "movedTo") }) {
            throw RecallError.conflict("This is an old copy. Recall's data was moved to \(moved).")
        }
    }

    func write<T>(_ body: (Database) throws -> T) throws -> T {
        let result = try pool.write { db in
            // A process that still has the old database open after a move must not run or change anything in it.
            if let moved = try Self.state(db, "movedTo") {
                throw RecallError.conflict("Recall's data was moved to \(moved).")
            }
            return try body(db)
        }
        signal.post()
        return result
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE categories (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
                    CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE);
                    CREATE TABLE tasks (
                        id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, notes TEXT NOT NULL, type TEXT NOT NULL,
                        categoryID INTEGER REFERENCES categories(id) ON DELETE SET NULL,
                        status TEXT NOT NULL, createdBy TEXT NOT NULL, createdAt DATETIME NOT NULL, updatedAt DATETIME NOT NULL,
                        nextRunAt DATETIME, snoozedUntil DATETIME, followUpAt DATETIME, awaitingSince DATETIME, dueAt DATETIME, lastRunAt DATETIME, lastStatus TEXT,
                        approvedHash TEXT, approvalNotifiedHash TEXT, actionBy TEXT NOT NULL, conditionKind TEXT, conditionPath TEXT,
                        notify BOOLEAN NOT NULL, notifyOnSuccess BOOLEAN NOT NULL, notifyOnFailure BOOLEAN NOT NULL, confirmEachRun BOOLEAN NOT NULL,
                        timeoutSeconds INTEGER NOT NULL, maxRetries INTEGER NOT NULL, retryDelaySeconds INTEGER NOT NULL,
                        missedPolicy TEXT NOT NULL, missedWindowMinutes INTEGER NOT NULL, followUpMinutes INTEGER
                    );
                    CREATE INDEX tasks_due ON tasks(dueAt) WHERE dueAt IS NOT NULL;
                    CREATE INDEX tasks_status ON tasks(status, updatedAt);
                    CREATE INDEX tasks_category ON tasks(categoryID);
                    CREATE TABLE task_tags (taskID TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, tagID INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE, PRIMARY KEY (taskID, tagID)) WITHOUT ROWID;
                    CREATE TABLE schedules (
                        taskID TEXT PRIMARY KEY NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                        kind TEXT NOT NULL, startAt DATETIME, every INTEGER NOT NULL, unit TEXT NOT NULL, weekdays TEXT NOT NULL, cron TEXT, timeZone TEXT NOT NULL, endAt DATETIME,
                        "trigger" TEXT, path TEXT, watchState TEXT
                    );
                    CREATE INDEX schedules_trigger ON schedules("trigger") WHERE "trigger" IS NOT NULL;
                    CREATE TABLE task_actions (taskID TEXT PRIMARY KEY NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, config TEXT NOT NULL);
                    CREATE TABLE task_dependencies (taskID TEXT PRIMARY KEY NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, dependsOnTaskID TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE);
                    CREATE INDEX task_dependencies_parent ON task_dependencies(dependsOnTaskID);
                    -- No foreign key to tasks: history is an audit trail, so it outlives a deleted task until log retention removes it.
                    CREATE TABLE executions (
                        id TEXT PRIMARY KEY NOT NULL, taskID TEXT NOT NULL, taskTitle TEXT NOT NULL, taskType TEXT NOT NULL, "trigger" TEXT NOT NULL, requestedBy TEXT NOT NULL,
                        scheduledAt DATETIME NOT NULL, runAfter DATETIME NOT NULL, startedAt DATETIME, endedAt DATETIME, status TEXT NOT NULL, exitCode INTEGER, error TEXT,
                        attempt INTEGER NOT NULL, pid INTEGER, pidStartedAt DOUBLE, cancelRequested BOOLEAN NOT NULL, asked BOOLEAN NOT NULL DEFAULT 0,
                        UNIQUE (taskID, scheduledAt, "trigger", attempt)
                    );
                    CREATE INDEX executions_status ON executions(status, runAfter);
                    CREATE INDEX executions_recent ON executions(scheduledAt);
                    CREATE TABLE execution_logs (id INTEGER PRIMARY KEY, executionID TEXT NOT NULL REFERENCES executions(id) ON DELETE CASCADE, stream TEXT NOT NULL, content TEXT NOT NULL, UNIQUE (executionID, stream));
                    CREATE TABLE snooze_history (id INTEGER PRIMARY KEY, taskID TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, snoozedAt DATETIME NOT NULL, snoozedUntil DATETIME NOT NULL, snoozedBy TEXT NOT NULL);
                    CREATE INDEX snooze_history_task ON snooze_history(taskID);
                    CREATE TABLE application_settings (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
                    """)
        }
        return migrator
    }

    // MARK: Settings

    public func settings() throws -> AppSettings { try pool.read(Self.settings) }

    public func updateSettings(_ edit: (inout AppSettings) -> Void) throws {
        try write { db in
            var settings = try Self.settings(db)
            edit(&settings)
            try Self.setState(
                db, "settings", String(decoding: JSONEncoder().encode(settings), as: UTF8.self))
        }
    }

    static func settings(_ db: Database) throws -> AppSettings {
        guard let json = try state(db, "settings") else { return AppSettings() }
        // Limits are applied on reading, so no stored value, wherever it came from, can crash the scheduler.
        return try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)).clamped
    }

    static func state(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(
            db, sql: "SELECT value FROM application_settings WHERE key = ?", arguments: [key])
    }

    static func setState(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(
            sql:
                "INSERT INTO application_settings (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
            arguments: [key, value])
    }

    // MARK: Backup and restore

    /// Every file SQLite may keep for one database.
    private static func files(_ database: URL) -> [URL] {
        ["", "-wal", "-shm", "-journal"].map { URL(fileURLWithPath: database.path + $0) }
    }

    private static func scratchFile(in folder: URL) -> URL {
        folder.appendingPathComponent(".recall-\(UUID().uuidString).sqlite")
    }

    private static func discard(_ database: URL) {
        files(database).forEach { try? FileManager.default.removeItem(at: $0) }
    }

    public func backup(to url: URL) throws {
        // Write next to the target and swap, so a failed backup never destroys an existing good one.
        let scratch = Self.scratchFile(in: url.deletingLastPathComponent())
        defer { Self.discard(scratch) }
        try pool.read { try Self.copy($0, to: scratch) }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: scratch)
        } else {
            try FileManager.default.moveItem(at: scratch, to: url)
        }
    }

    private static func copy(_ db: Database, to file: URL) throws {
        let created = Darwin.open(file.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard created >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        close(created)
        let target = try DatabaseQueue(path: file.path)
        try target.writeWithoutTransaction { copy in
            try db.backup(to: copy)
            // One self-contained file, rewritten so that deleted text does not live on in unused pages.
            try copy.execute(sql: "PRAGMA journal_mode = DELETE; VACUUM")
        }
        try target.close()
    }

    /// Replaces all data with a backup. The file could have come from anywhere, so a private copy is checked and cleaned first, and the live database only ever receives the clean copy. If anything is wrong, nothing changes.
    public func restore(from url: URL) throws {
        let scratch = Self.scratchFile(in: directory)
        defer { Self.discard(scratch) }
        // Copying a link would copy the link itself, and the clean-up below would then change the file it points to.
        let original = url.resolvingSymlinksInPath()
        guard try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw RecallError.invalid("Choose a backup file.")
        }
        try FileManager.default.copyItem(at: original, to: scratch)
        chmod(scratch.path, 0o600)
        let source = try DatabaseQueue(path: scratch.path)
        let pageSize = try pool.read { try Int.fetchOne($0, sql: "PRAGMA page_size") }
        try source.read { db in
            guard try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok",
                try Int.fetchOne(db, sql: "PRAGMA page_size") == pageSize
            else { throw RecallError.invalid("That backup file is damaged.") }
            guard try db.tableExists("grdb_migrations"),
                try Self.migrator.appliedIdentifiers(db).contains("v1"),
                try !Self.migrator.hasBeenSuperseded(db)
            else {
                throw RecallError.invalid(
                    "That file is not a Recall backup, or it was made by a newer version.")
            }
        }
        try Self.migrator.migrate(source)
        // Triggers, views, indexes and constraints are all code or rules that could interfere with the clean-up below, so only the exact schema Recall creates is accepted.
        let fresh = try DatabaseQueue()
        try Self.migrator.migrate(fresh)
        func schema(_ database: DatabaseQueue) throws -> [String] {
            try database.read {
                try String.fetchAll(
                    $0,
                    sql:
                        "SELECT type || ' ' || name || ' ' || COALESCE(sql, '') FROM sqlite_master ORDER BY 1"
                )
            }
        }
        guard try schema(source) == schema(fresh) else {
            throw RecallError.invalid(
                "That backup does not have the structure Recall uses, so it was not restored.")
        }

        // SQLite lets any column hold any kind of value, but the code that reads it back does not expect a number where a date belongs.
        try source.read { db in
            for table in try String.fetchAll(
                db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
            {
                for column in try Row.fetchAll(
                    db, sql: "SELECT name, type FROM pragma_table_info(?)", arguments: [table])
                {
                    let expected =
                        switch column["type"] as String {
                        case "TEXT", "DATETIME": "'text'"
                        case "DOUBLE": "'real', 'integer'"
                        default: "'integer'"
                        }
                    guard
                        try Bool.fetchOne(
                            db,
                            sql:
                                "SELECT EXISTS (SELECT 1 FROM \(table) WHERE typeof(\"\(column["name"] as String)\") NOT IN (\(expected), 'null'))"
                        ) == false
                    else {
                        throw RecallError.invalid(
                            "That backup contains values Recall cannot read, so it was not restored."
                        )
                    }
                }
            }
        }

        let local = try pool.read { db in
            (
                settings: try? Self.settings(db),
                state: try ["loginSession", "heartbeat", "runnerPID"].map {
                    ($0, try Self.state(db, $0))
                }
            )
        }
        try source.write { db in
            try db.execute(sql: "UPDATE tasks SET approvedHash = NULL, approvalNotifiedHash = NULL")
            try db.execute(
                sql:
                    "UPDATE executions SET status = 'interrupted', endedAt = COALESCE(endedAt, startedAt, scheduledAt), pid = NULL WHERE status IN ('queued', 'awaitingConfirmation', 'running')"
            )
            guard
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM tasks WHERE approvedHash IS NOT NULL") == 0
            else { throw RecallError.invalid("The approvals in that backup could not be cleared.") }
            // Reading everything back proves this version can load it. One unreadable row would otherwise lock the user out of their data.
            for task in try Self.load(db) {
                var schedule = task.schedule
                // Deleting a task leaves the ones that followed it without a parent, which is fine here.
                if schedule.trigger == .afterTask, schedule.afterTaskID == nil {
                    schedule.afterTaskID = "none"
                }
                try schedule.validate()
                try task.options.validate()
                // Saving works out the due time again instead of trusting the one in the file.
                try Self.save(db, task)
            }
            _ = try Execution.fetchAll(db)
            // Where programs are found belongs to this Mac, not to the backup.
            var settings = try Self.settings(db)
            let current = local.settings ?? AppSettings()
            settings.commandPath = current.commandPath
            settings.claudePath = current.claudePath
            settings.defaultWorkingDirectory = current.defaultWorkingDirectory
            try Self.setState(
                db, "settings", String(decoding: JSONEncoder().encode(settings), as: UTF8.self))
            try db.execute(sql: "DELETE FROM application_settings WHERE key <> 'settings'")
            for (key, value) in local.state { if let value { try Self.setState(db, key, value) } }
        }
        try withRunnerStopped {
            try backup(to: directory.appendingPathComponent("before-restore.sqlite"))
            try source.backup(to: pool)
        }
        signal.post()
    }

    /// The background agent works on the user's own database only. Any other one, such as a test's, must leave it alone.
    var belongsToInstalledRunner: Bool {
        !Config.isOverridden
            && (try? Config.dataDirectory())?.standardizedFileURL.path
                == directory.standardizedFileURL.path
    }

    /// Replacing or moving the database under a working scheduler could lose a run or do it twice.
    private func withRunnerStopped(_ body: () throws -> Void) throws {
        guard
            try pool.read({
                try Int.fetchOne(
                    $0, sql: "SELECT COUNT(*) FROM executions WHERE status = 'running'")
            }) == 0
        else {
            throw RecallError.conflict(
                "Wait for running tasks to finish, or stop them, and try again.")
        }
        let managed = belongsToInstalledRunner && RunnerAgent.isInstalled
        if managed { try RunnerAgent.uninstall() }
        let result = Result {
            // launchd does not wait for the process to end. The runner holds this lock for as long as it lives.
            let lock = Darwin.open(
                directory.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC,
                0o600)
            defer { close(lock) }
            var free = false
            for _ in 0..<40 {
                free = flock(lock, LOCK_EX | LOCK_NB) == 0
                if free { break }
                usleep(250_000)
            }
            guard free else {
                throw RecallError.conflict(
                    "The background scheduler did not stop. Try again in a moment.")
            }
            try body()
        }
        // Whatever happened, the scheduler has to come back.
        if managed { try RunnerAgent.install() }
        try result.get()
    }

    /// Copies the database to another folder and points Recall at it. The old file stays, marked so that nothing opens it by accident. Open a new `Store` afterwards.
    public func relocate(to folder: URL) throws {
        let target = folder.appendingPathComponent("recall.sqlite")
        // A leftover write-ahead log would be replayed over the new copy.
        guard
            !Self.files(target).contains(where: { FileManager.default.fileExists(atPath: $0.path) })
        else {
            throw RecallError.conflict(
                "That folder already contains Recall database files (recall.sqlite, recall.sqlite-wal or recall.sqlite-shm). Move them away first."
            )
        }
        try withRunnerStopped {
            // The write lock is held throughout, so no other process can add something to the old database after it was copied.
            try pool.write { db in
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                // SQLite cannot copy through the connection that holds the write lock, so a second one reads.
                var configuration = Configuration()
                configuration.readonly = true
                try DatabaseQueue(path: databaseURL.path, configuration: configuration).read {
                    try Self.copy($0, to: target)
                }
                _ = try Store(directory: folder)
                try Self.setState(db, "movedTo", folder.path)
                try Config.setDataDirectory(folder)
            }
        }
    }
}
