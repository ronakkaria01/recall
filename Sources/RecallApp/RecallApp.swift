import AppKit
import RecallCore
import ServiceManagement
import SwiftUI

@main
struct RecallApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel().environment(delegate.model)
        } label: {
            MenuBarLabel(model: delegate.model)
        }.menuBarExtraStyle(.window)
        Window("Recall", id: "main") { MainWindow().environment(delegate.model) }
            .defaultSize(width: 1080, height: 700)
            .commands { AppCommands(model: delegate.model) }
        Settings { SettingsView().environment(delegate.model) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // For uninstall.sh: macOS lets only the app itself remove its login item.
        if CommandLine.arguments.contains("--remove-login-item") {
            try? SMAppService.mainApp.unregister()
            exit(0)
        }
        // Typographic quotes and dashes would silently break commands, paths and tool rules typed into the editor.
        for key in [
            "NSAutomaticQuoteSubstitutionEnabled", "NSAutomaticDashSubstitutionEnabled",
            "NSAutomaticPeriodSubstitutionEnabled", "NSAutomaticTextReplacementEnabled",
        ] { UserDefaults.standard.set(false, forKey: key) }
        // Handled here rather than with onOpenURL, which needs a window to be open already.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOpened), name: NSWindow.didBecomeMainNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification,
            object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
            Visible.selfCheck()
        #endif
        quitIfOnReadOnlyVolume()
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin =
            event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == OSType(keyAELaunchedAsLogInItem)
        model.start()
        installRunner()
        startAtLoginByDefault()
        // Opened from Finder shows the window. Started at login or by the background scheduler stays quietly in the menu bar.
        if !atLogin, !CommandLine.arguments.contains("--menu-bar-only") {
            DispatchQueue.main.async { self.model.openMainWindow() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        model.openMainWindow()
        return false
    }

    @objc private func openURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        if let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue.flatMap(
            URL.init(string:))
        {
            model.handle(url)
        }
    }

    /// Recall is a menu bar app, but gets a Dock icon and a menu bar while one of its windows is open.
    @objc private func windowOpened(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    @objc private func windowClosed(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        guard
            !NSApp.windows.contains(where: {
                $0 !== closing && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized)
            })
        else { return }
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }

    /// Without the app there is no menu bar icon, so it starts at login unless the user turns that off in Settings. Set up once, so their choice stays.
    private func startAtLoginByDefault() {
        guard !Config.isOverridden, !UserDefaults.standard.bool(forKey: "loginItemOffered") else {
            return
        }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "loginItemOffered")
        } catch {
            log.error("Could not open at login: \(error.localizedDescription, privacy: .public)")
        }
        log.notice("Opens at login: \(SMAppService.mainApp.status == .enabled)")
    }

    /// Opened from a disk image, or from the read-only copy macOS makes of a download. The background runner would be started from a place that goes away, and reminders would stop without a word.
    private func quitIfOnReadOnlyVolume() {
        let values = try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        guard values?.volumeIsReadOnly == true else { return }
        let alert = NSAlert()
        alert.messageText = "Move Recall to Applications first"
        alert.informativeText =
            "Drag Recall into your Applications folder, then open it from there. If it ran from here, your reminders would stop working later."
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        alert.runModal()
        exit(0)
    }

    private func installRunner() {
        guard ProcessInfo.processInfo.environment["RECALL_HOME"] == nil,
            !UserDefaults.standard.bool(forKey: "runnerRemoved"),
            FileManager.default.isExecutableFile(atPath: RunnerAgent.bundledRunner.path)
        else { return }
        Task {
            do {
                try await Task.detached {
                    if !RunnerAgent.isCurrent() { try RunnerAgent.install() }
                }.value
            } catch { model.show(error, title: "Recall could not start its scheduler") }
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Quick capture…") { model.present(.capture) }.keyboardShortcut("n")
            Button("New task…") { model.newTask() }.keyboardShortcut(
                "n", modifiers: [.command, .shift])
        }
        // Command-Q is a habit, and losing the menu bar icon to it means missing questions from Recall.
        CommandGroup(replacing: .appTermination) {
            Button("Close Recall, keep menu bar icon") {
                NSApp.windows.filter { $0.canBecomeMain && $0.isVisible }.forEach {
                    $0.performClose(nil)
                }
            }.keyboardShortcut("q")
            Button("Quit and remove menu bar icon") { NSApp.terminate(nil) }.keyboardShortcut(
                "q", modifiers: [.command, .option])
        }
        CommandMenu("Task") {
            if let task = model.task(model.selection), model.sheet == nil, model.sidebar != .history
            {
                TaskActions(model: model, task: task, shortcuts: true)
            } else {
                Text("No task selected")
            }
        }
        CommandMenu("Scheduler") {
            PauseSchedulerButton(model: model).labelStyle(.titleOnly).keyboardShortcut(
                "p", modifiers: [.command, .option])
        }
        SidebarCommands()
        // There is no help book, so no menu item that would only say so.
        CommandGroup(replacing: .help) {}
    }
}
