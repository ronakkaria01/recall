import Darwin
import Foundation
import Security
import notify
import os

public let log = Logger(subsystem: "local.recall", category: "recall")

/// `config.json` holds only what must be known before the database opens. Everything else lives in SQLite.
public struct Config: Codable, Sendable {
    public var dataDirectory: String?

    /// True when working on a separate database, which must never touch the user's real background agent or Keychain items.
    public static var isOverridden: Bool {
        ProcessInfo.processInfo.environment["RECALL_HOME"]?.isEmpty == false
    }

    public static var home: URL {
        if let override = ProcessInfo.processInfo.environment["RECALL_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Recall", isDirectory: true)
    }

    private static var file: URL { home.appendingPathComponent("config.json") }

    /// Throws when the file exists but cannot be read. Falling back to the default folder would run whatever old copy is still there.
    public static func dataDirectory() throws -> URL {
        guard FileManager.default.fileExists(atPath: file.path) else { return home }
        do {
            guard
                let path = try JSONDecoder().decode(Config.self, from: Data(contentsOf: file))
                    .dataDirectory, !path.isEmpty
            else { return home }
            return URL(fileURLWithPath: path.expandingTilde, isDirectory: true)
        } catch {
            throw RecallError.conflict(
                "\(file.path) is damaged, so Recall does not know where its data is. Fix or delete that file."
            )
        }
    }

    public static func setDataDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Config(dataDirectory: url.path)).write(to: file, options: .atomic)
    }
}

/// Tells the other Recall processes that the database changed. Carries no data, so nothing about a task leaves SQLite.
public final class ChangeSignal: Sendable {
    private let name: String

    init(path: String) {
        // One name per database keeps test databases and the real one from waking each other.
        name =
            "local.recall.changed.\(path.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) })"
    }

    public func post() { notify_post(name) }

    /// The observation lasts for the life of the process.
    public func observe(on queue: DispatchQueue = .main, _ handler: @escaping @Sendable () -> Void)
    {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, queue) { _ in handler() }
    }
}

public enum Secrets {
    /// The runner works unattended. If macOS would show a password prompt, for example after the app was rebuilt, reading must fail at once instead of hanging behind a dialog nobody sees.
    public static func neverPrompt() { SecKeychainSetUserInteractionAllowed(false) }

    private static func query(_ taskID: String, _ name: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "local.recall.secret",
            kSecAttrAccount: "\(taskID)/\(name)",
        ]
    }

    public static func read(taskID: String, name: String) -> String? {
        var item: CFTypeRef?
        guard
            SecItemCopyMatching(
                query(taskID, name).merging([kSecReturnData: true]) { a, _ in a } as CFDictionary,
                &item) == errSecSuccess, let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func exists(taskID: String, name: String) -> Bool {
        SecItemCopyMatching(query(taskID, name) as CFDictionary, nil) == errSecSuccess
    }

    public static func write(taskID: String, name: String, value: String) throws {
        SecItemDelete(query(taskID, name) as CFDictionary)
        let status = SecItemAdd(
            query(taskID, name).merging([
                kSecValueData: Data(value.utf8), kSecAttrLabel: "Recall: \(name)",
            ]) { a, _ in a } as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw RecallError.conflict("The Keychain refused to store \(name) (error \(status)).")
        }
    }

    /// Removes values that no task uses any more. An empty list is far more likely to mean the wrong database than no secrets, so it removes nothing.
    public static func prune(for tasks: [RecallTask]) {
        guard !tasks.isEmpty else { return }
        let used = Set(
            tasks.flatMap { task in
                task.action.environment.filter(\.secret).map { "\(task.id)/\($0.name)" }
            })
        var items: CFTypeRef?
        guard
            SecItemCopyMatching(
                [
                    kSecClass: kSecClassGenericPassword, kSecAttrService: "local.recall.secret",
                    kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true,
                ] as CFDictionary, &items) == errSecSuccess, let found = items as? [[CFString: Any]]
        else { return }
        for case let account as String in found.map({ $0[kSecAttrAccount] }) {
            let parts = account.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2, !used.contains(account) {
                SecItemDelete(query(parts[0], parts[1]) as CFDictionary)
            }
        }
    }

    /// Has the runner create the Keychain item, so the runner is the program trusted to read it and no prompt appears in the middle of the night.
    public static func storeViaRunner(taskID: String, name: String, value: String) throws {
        let process = Process()
        let input = Pipe()
        process.executableURL = RunnerAgent.bundledRunner
        process.arguments = ["--set-secret", taskID, name]
        process.standardInput = input
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(value.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RecallError.conflict("The Keychain refused to store \(name).")
        }
    }
}

/// Installs the background runner as a per-user LaunchAgent. launchd starts it at login and restarts it if it crashes.
public enum RunnerAgent {
    public static let label = "local.recall.runner"
    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/LaunchAgents/\(label).plist")
    }
    private static var domain: String { "gui/\(getuid())" }

    /// The runner is a nested app bundle, because macOS only delivers notifications for processes that have one.
    public static var bundledRunner: URL {
        Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Library/RecallRunner.app/Contents/MacOS/RecallRunner")
    }

    public static var isInstalled: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// False when the agent is missing or still points at an app that has since been moved.
    public static func isCurrent(runner: URL = bundledRunner) -> Bool {
        guard let plist = NSDictionary(contentsOf: plistURL),
            let arguments = plist["ProgramArguments"] as? [String]
        else { return false }
        return arguments.first == runner.path && isInstalled
    }

    public static func install(runner: URL = bundledRunner) throws {
        guard FileManager.default.isExecutableFile(atPath: runner.path) else {
            throw RecallError.invalid(
                "The background runner is missing from the app. Reinstall Recall.")
        }
        let plist: [String: Any] = [
            "Label": label, "ProgramArguments": [runner.path],
            "EnvironmentVariables": ["RECALL_AGENT": "1"], "RunAtLoad": true, "KeepAlive": true,
            "ThrottleInterval": 10, "LimitLoadToSessionType": "Aqua",
            "AssociatedBundleIdentifiers": ["local.recall.app"],
        ]
        try FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
            to: plistURL, options: .atomic)
        launchctl(["bootout", "\(domain)/\(label)"])
        // bootout returns before the old process has gone, and bootstrap fails until it has.
        for _ in 0..<20 {
            if launchctl(["bootstrap", domain, plistURL.path]) == 0 { break }
            usleep(250_000)
        }
        guard isInstalled else {
            throw RecallError.conflict(
                "macOS did not start the background runner. Check System Settings > General > Login Items."
            )
        }
    }

    public static func uninstall() throws {
        launchctl(["bootout", "\(domain)/\(label)"])
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    public static func restart() { launchctl(["kickstart", "-k", "\(domain)/\(label)"]) }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

public enum LoginSession {
    /// When the current console session began, used to tell a login apart from a runner restart.
    public static var startedAt: Date? {
        setutxent()
        defer { endutxent() }
        while let entry = getutxent()?.pointee {
            var line = entry.ut_line
            let name = withUnsafeBytes(of: &line) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if entry.ut_type == USER_PROCESS, name == "console" {
                return Date(timeIntervalSince1970: Double(entry.ut_tv.tv_sec))
            }
        }
        return nil
    }
}
