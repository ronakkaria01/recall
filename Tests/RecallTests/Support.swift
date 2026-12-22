import Foundation
import Testing

@testable import RecallCore

/// A store in its own temporary folder, so tests never touch real data or each other.
func temporaryStore() throws -> Store { try Store(directory: temporaryFolder()) }

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "recall-tests/\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func date(_ text: String, _ zone: String = "Europe/London") -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: zone)
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text)!
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func set(_ date: Date) { lock.withLock { value = date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

actor RecordingNotifier: Notifier {
    private(set) var posted: [RecallNotification] = []
    private(set) var kept: Set<String> = []
    func post(_ notification: RecallNotification) { posted.append(notification) }
    func withdraw(except identifiers: Set<String>) { kept = identifiers }
    func kinds() -> [RecallNotification.Kind] { posted.map(\.kind) }
}

/// Stands in for real processes. Each run takes the next outcome, and the last one repeats.
final class MockExecutor: Executor, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Outcome]
    private var started: [String] = []
    private var active = 0
    private var peak = 0
    let hold: Duration

    init(_ outcomes: [Outcome] = [Outcome(status: .succeeded, exitCode: 0)], hold: Duration = .zero)
    {
        self.outcomes = outcomes
        self.hold = hold
    }

    var runs: [String] { lock.withLock { started } }
    var mostAtOnce: Int { lock.withLock { peak } }

    func run(
        _ job: Job, onStart: @escaping @Sendable (Int32) -> Void,
        onOutput: @escaping @Sendable (ExecutionOutput) -> Void
    ) async -> Outcome {
        let outcome = lock.withLock {
            started.append(job.task.id)
            active += 1
            peak = max(peak, active)
            return outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        }
        defer { lock.withLock { active -= 1 } }
        do { try await Task.sleep(for: hold) } catch { return Outcome(status: .cancelled) }
        return outcome
    }
}

struct Harness {
    let store: Store
    let clock: TestClock
    let notifier = RecordingNotifier()
    let executor: MockExecutor
    let engine: Engine

    init(
        at start: Date = date("2026-03-02 09:00"), executor: MockExecutor = MockExecutor(),
        store: Store? = nil
    ) throws {
        let clock = TestClock(start)
        self.store = try store ?? temporaryStore()
        self.clock = clock
        self.executor = executor
        engine = Engine(store: self.store, notifier: notifier, executor: executor) { clock.now }
    }

    func tick(advance seconds: TimeInterval = 0) async throws {
        clock.advance(seconds)
        try await engine.tick()
        await engine.drain()
    }

    @discardableResult
    func add(
        _ title: String = "Task",
        _ action: Action = .command(CommandAction(steps: [["/usr/bin/true"]])),
        in seconds: TimeInterval = 60, schedule: Schedule? = nil, by actor: Actor = .user,
        _ edit: (inout RecallTask) -> Void = { _ in }
    ) throws -> RecallTask {
        var task = RecallTask(
            title: title, action: action,
            schedule: schedule ?? .once(clock.now.addingTimeInterval(seconds)))
        edit(&task)
        return try store.create(task, by: actor, now: clock.now)
    }
}
