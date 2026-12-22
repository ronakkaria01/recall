import AppKit
import RecallCore

/// The background service. launchd starts it at login, it owns all scheduled work, and it never shows a window.
let arguments = CommandLine.arguments.dropFirst()

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

switch arguments.first {
case "--install":
    do {
        try RunnerAgent.install(
            runner: URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]))
    } catch { fail(error.localizedDescription) }
    exit(0)
case "--uninstall":
    do { try RunnerAgent.uninstall() } catch { fail(error.localizedDescription) }
    exit(0)
case "--set-secret":
    // Creating the item here makes this program the one the Keychain trusts to read it. The value arrives on stdin, so it never appears in the process list.
    let rest = Array(arguments.dropFirst())
    guard rest.count == 2, let data = try? FileHandle.standardInput.readToEnd(),
        let value = String(data: data, encoding: .utf8), !value.isEmpty
    else {
        fail("Usage: RecallRunner --set-secret <task id> <name>, with the value on standard input.")
    }
    do { try Secrets.write(taskID: rest[0], name: rest[1], value: value) } catch {
        fail(error.localizedDescription)
    }
    exit(0)
default: break
}

Secrets.neverPrompt()

let store: Store
do { store = try Store.open() } catch {
    log.fault("Cannot open the database: \(error.localizedDescription, privacy: .public)")
    fail(error.localizedDescription)
}

// macOS itself starts this app when someone clicks a notification and launchd's copy is not running. That copy may answer the click, but it must not become a second scheduler outside launchd's control.
let managed = ProcessInfo.processInfo.environment["RECALL_AGENT"] != nil || Config.isOverridden

// Two runners on one database would both try to recover each other's work, so only one may hold this lock.
let lockFile =
    !managed
    ? -1
    : open(
        store.directory.appendingPathComponent("runner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC,
        0o600)
guard !managed || (lockFile >= 0 && flock(lockFile, LOCK_EX | LOCK_NB) == 0) else {
    fail("Another Recall runner is already using this database.")
}

let host = Host(store: store, managed: managed)
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.delegate = host
NSApplication.shared.run()
