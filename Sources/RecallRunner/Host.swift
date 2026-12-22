import AppKit
import RecallCore

/// Decides when the engine ticks: at the next due time, when the database or a watched file changes, and when the Mac wakes.
@MainActor
final class Host: NSObject, NSApplicationDelegate {
    private let store: Store
    private let managed: Bool
    private let engine: Engine
    private let notifications: NotificationManager
    private let watcher = FileWatcher()
    private var timer: DispatchSourceTimer?
    private var signals: [DispatchSourceSignal] = []
    private var ticking = false
    private var tickAgain = false

    init(store: Store, managed: Bool) {
        self.store = store
        self.managed = managed
        notifications = NotificationManager(store: store)
        engine = Engine(store: store, notifier: notifications, executor: SystemExecutor())
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        notifications.activate()
        guard managed else {
            // Long enough for macOS to hand over the click that started this copy.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(0) }
            return
        }
        store.signal.observe { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.shutDown() } }
            source.resume()
            signals.append(source)
        }
        Task {
            do {
                try await engine.start(sessionStart: LoginSession.startedAt) { [self] in
                    Task { @MainActor in tick() }
                }
            } catch {
                // Without recovery, interrupted runs would block their tasks for the whole session, so let launchd start over.
                log.fault("Recovery failed: \(error.localizedDescription, privacy: .public)")
                exit(1)
            }
            // Only for the real database: a runner on a test database knows none of the user's tasks and would delete all their secrets.
            if !Config.isOverridden, let tasks = try? store.tasks() { Secrets.prune(for: tasks) }
            log.notice("Runner started")
            tick()
        }
    }

    private func didWake() {
        Task {
            do { try await engine.macDidWake() } catch {
                log.error("Wake tasks failed: \(error.localizedDescription, privacy: .public)")
            }
            tick()
        }
    }

    private func shutDown() {
        Task {
            await engine.stop()
            exit(0)
        }
    }

    /// Requests that arrive during a tick are folded into one more tick afterwards.
    private func tick() {
        guard !ticking else {
            tickAgain = true
            return
        }
        ticking = true
        Task {
            var next: Date?
            repeat {
                tickAgain = false
                do {
                    await notifications.checkPermission()
                    next = try await engine.tick()
                    watcher.watch(try store.watchedPaths()) { [self] in tick() }
                } catch {
                    // Usually a database held by another program. Nothing is lost, the next tick sees the same work.
                    log.error("Tick failed: \(error.localizedDescription, privacy: .public)")
                    next = Date().addingTimeInterval(5)
                }
            } while tickAgain
            ticking = false
            schedule(next)
        }
    }

    /// Never sleeps longer than a minute, which keeps the heartbeat fresh and bounds the effect of any missed event. A wall-clock timer also fires promptly after sleep.
    private func schedule(_ next: Date?) {
        let delay = min(max((next ?? .distantFuture).timeIntervalSinceNow, 0.05), 60)
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        timer.resume()
        self.timer = timer
    }
}

/// FSEvents on the folders that contain watched paths, so nothing is polled. The engine compares the files themselves.
@MainActor
final class FileWatcher {
    private var files: [String: String] = [:]
    private var folders: Set<String> = []
    private var stream: FSEventStreamRef?
    private var onChange: (() -> Void)?

    /// Events cover everything below a folder. Only a change to a watched path is worth a tick.
    private func eventArrived() {
        if files.contains(where: { Store.fingerprint($0.key) != $0.value }) { onChange?() }
    }

    func watch(_ paths: Set<String>, onChange: @escaping () -> Void) {
        self.onChange = onChange
        files = Dictionary(uniqueKeysWithValues: paths.map { ($0, Store.fingerprint($0)) })
        // A watched file may not exist yet, and neither may its folder, so watch the nearest parent that does.
        let folders = Set(
            paths.map { path in
                var folder = (path as NSString).deletingLastPathComponent
                while folder.count > 1, !FileManager.default.fileExists(atPath: folder) {
                    folder = (folder as NSString).deletingLastPathComponent
                }
                return folder
            }.filter { $0 != "/" })
        guard folders != self.folders else { return }
        self.folders = folders
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        guard !folders.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.eventArrived() }
        }
        stream = FSEventStreamCreate(
            nil, callback, &context, Array(folders) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }
}
