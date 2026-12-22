import Foundation

public protocol Notifier: Sendable {
    func post(_ notification: RecallNotification) async
    /// Removes reminders and questions that have been dealt with. `identifiers` lists the ones still open.
    func withdraw(except identifiers: Set<String>) async
}

public protocol Executor: Sendable {
    /// Must return promptly, with status `.cancelled`, when the surrounding task is cancelled.
    func run(
        _ job: Job, onStart: @escaping @Sendable (Int32) -> Void,
        onOutput: @escaping @Sendable (ExecutionOutput) -> Void
    ) async -> Outcome
}

/// The scheduler. It keeps no essential state: everything is read from SQLite on each tick, so a restart loses nothing.
public actor Engine {
    private let store: Store
    private let notifier: Notifier
    private let executor: Executor
    private let clock: @Sendable () -> Date
    private var running: [String: Task<Void, Never>] = [:]
    private var lastPrune = Date.distantPast
    private var stopping = false
    /// Asks the host to tick again soon, for example because a slot became free.
    private var wake: @Sendable () -> Void = {}

    public init(
        store: Store, notifier: Notifier, executor: Executor,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.notifier = notifier
        self.executor = executor
        self.clock = clock
    }

    public func start(sessionStart: Date?, wake: @escaping @Sendable () -> Void = {}) async throws {
        self.wake = wake
        try store.heartbeat(now: clock())
        await post(try store.recover(now: clock()))
        await post(try store.handleLogin(sessionStart: sessionStart, now: clock()))
    }

    public func macDidWake() async throws { await post(try store.fire(.wake, now: clock())) }

    /// Runs everything that is due and returns when to tick next.
    @discardableResult
    public func tick() async throws -> Date? {
        guard !stopping else { return nil }
        let now = clock()
        try store.heartbeat(now: now)
        for id in try store.cancelRequests() { running[id]?.cancel() }
        var notifications: [RecallNotification] = []
        var unapproved: [String] = []
        do {
            notifications += try store.checkFileTriggers(now: now)
            notifications += try store.enqueueDue(now: now)
            let questions = try store.pendingQuestions(now: now)
            notifications += questions.notifications
            unapproved = questions.unapproved
            while !stopping, let job = try store.claimNext(now: now) {
                if job.task.type == .reminder {
                    // Delivered before it is marked done: after a crash in between, recovery shows it again rather than losing it.
                    if job.task.options.notify, job.settings.notificationsEnabled {
                        await notifier.post(
                            RecallNotification(
                                kind: .reminder, taskID: job.task.id, executionID: job.execution.id,
                                title: job.task.title, body: job.task.notes))
                    }
                    notifications += await save(job.execution.id, Outcome(status: .succeeded))
                } else {
                    launch(job)
                }
            }
        } catch {
            // SQLite already records these as sent, so they must go out even though the rest of the tick failed.
            await post(notifications)
            throw error
        }
        await post(notifications)
        await notifier.withdraw(except: try store.openQuestions(unapproved: unapproved))
        if now.timeIntervalSince(lastPrune) > 21_600 {
            lastPrune = now
            try store.prune(now: now)
        }
        // Work that is due but still queued is waiting for a slot, and finishing a run wakes the host, so there is no time to report for it.
        return try store.nextWake().flatMap { $0 > now ? $0 : nil }
    }

    private func launch(_ job: Job) {
        let id = job.execution.id
        running[id] = Task { [store, executor] in
            // Keeps the Mac from idling to sleep halfway through a run. Closing the lid still sleeps it.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Running a scheduled task")
            let outcome = await executor.run(
                job, onStart: { pid in try? store.recordProcess(id, pid: pid) },
                onOutput: { output in try? store.saveOutput(id, output) })
            ProcessInfo.processInfo.endActivity(activity)
            await self.finished(id, outcome)
        }
    }

    private func finished(_ id: String, _ outcome: Outcome) async {
        var outcome = outcome
        // Ended by a logout or restart, not by the user, so it is reported and retried like any other interruption.
        if stopping, outcome.status == .cancelled {
            outcome = Outcome(
                status: .interrupted, exitCode: outcome.exitCode,
                error: "Recall was stopped while this was running, for example by a restart.",
                output: outcome.output)
        }
        await post(await save(id, outcome))
        running[id] = nil
        wake()
    }

    /// The work is done, so its result must not be lost to a locked database, and a run left marked as running would block its task. Keeps trying until it is saved.
    private func save(_ id: String, _ outcome: Outcome) async -> [RecallNotification] {
        var delay = 1
        while true {
            do { return try store.finish(id, outcome, now: clock()) } catch {
                log.error(
                    "Could not save the result of \(id, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                // Not Task.sleep, which returns at once in a task that was cancelled.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(delay)) {
                        continuation.resume()
                    }
                }
                delay = min(delay * 2, 30)
            }
        }
    }

    /// Waits for current work. Used by tests and by shutdown.
    public func drain() async { while let task = running.values.first { await task.value } }

    /// Ends running processes so they are recorded as cancelled instead of being orphaned.
    public func stop() async {
        stopping = true
        running.values.forEach { $0.cancel() }
        await drain()
    }

    private func post(_ notifications: [RecallNotification]) async {
        guard !notifications.isEmpty, (try? store.settings().notificationsEnabled) != false else {
            return
        }
        for notification in notifications { await notifier.post(notification) }
    }
}
