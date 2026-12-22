import AppKit
import RecallCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            SchedulerSettings().tabItem { Label("Scheduler", systemImage: "clock") }
            ClaudeSettings().tabItem { Label("Claude", systemImage: "sparkles") }
            DataSettings().tabItem { Label("Data", systemImage: "externaldrive") }
        }
        .frame(width: 540)
    }
}

/// Saves when the user finishes typing, not on every key.
private struct SettingPathField: View {
    let title: String
    @Binding var value: String
    let prompt: String
    var folders = false
    @State private var text = ""

    var body: some View {
        PathField(title: title, path: $text, prompt: prompt, folders: folders, files: !folders) {
            if text != value { value = text }
        }.onAppear { text = value }.onChange(of: value) { text = value }
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var installed: Bool?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Open Recall in the menu bar at login",
                    isOn: Binding {
                        opensAtLogin
                    } set: { on in
                        do {
                            if on {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch { model.show(error) }
                        opensAtLogin = SMAppService.mainApp.status == .enabled
                    })
                SettingPathField(
                    title: "Default folder for commands",
                    value: model.setting(\.defaultWorkingDirectory), prompt: "~", folders: true)
                IntervalField(
                    "Default snooze", value: model.setting(\.defaultSnoozeMinutes), scale: .minutes
                ).id(model.loaded)
            }
            Section("Background scheduler") {
                LabeledContent("Status") {
                    let state = SchedulerState(model.status)
                    VStack(alignment: .trailing) {
                        Label(state.label, systemImage: state.symbol).foregroundStyle(state.colour)
                        if let last = model.status?.lastHeartbeat {
                            Text("Last checked in \(last.relative(to: model.now))").font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(installed == true ? "Reinstall" : "Install") {
                        run {
                            UserDefaults.standard.set(false, forKey: "runnerRemoved")
                            try RunnerAgent.install()
                        }
                    }
                    Button("Restart") { run { RunnerAgent.restart() } }.disabled(installed != true)
                    Button("Remove…") {
                        if model.confirm(
                            "Remove the background scheduler?",
                            "Reminders and tasks stop until you install it again. Your tasks are kept.",
                            button: "Remove")
                        {
                            run {
                                UserDefaults.standard.set(true, forKey: "runnerRemoved")
                                try RunnerAgent.uninstall()
                            }
                        }
                    }
                    .disabled(installed != true)
                }
                .disabled(busy)
            }
            Section("Notifications") {
                Toggle("Show notifications", isOn: model.setting(\.notificationsEnabled))
                HStack {
                    Text(
                        model.notificationsBlocked
                            ? "Turned off for Recall in System Settings, so no banners appear."
                            : "Notifications come from Recall's scheduler."
                    ).font(.callout).foregroundStyle(
                        model.notificationsBlocked ? .orange : .secondary)
                    Spacer()
                    Button("Open System Settings…", action: NotificationsOffNotice.openSettings)
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task { installed = await Task.detached { RunnerAgent.isInstalled }.value }
    }

    private func run(_ action: @escaping @Sendable () throws -> Void) {
        busy = true
        Task {
            do { try await Task.detached { try action() }.value } catch { model.show(error) }
            installed = await Task.detached { RunnerAgent.isInstalled }.value
            busy = false
            model.reload()
        }
    }
}

private struct SchedulerSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("New commands, scripts and AI tasks") {
                Toggle("Ask before each run", isOn: model.setting(\.confirmNewCommands))
                Picker(
                    "If the Mac was off or asleep", selection: model.setting(\.missedCommandPolicy)
                ) { ForEach(MissedPolicy.allCases, id: \.self) { Text($0.label) } }
                IntervalField(
                    "Stop them after", value: model.setting(\.defaultTimeoutSeconds),
                    scale: .seconds)
            }
            Section("Running") {
                Stepper(
                    "Run at most \(model.settings.maxConcurrent) at the same time",
                    value: model.setting(\.maxConcurrent), in: 1...32)
                IntervalField(
                    "Count as missed when later than", value: model.setting(\.missedGraceSeconds),
                    scale: .seconds)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .id(model.loaded)
    }
}

private struct ClaudeSettings: View {
    @Environment(AppModel.self) private var model
    @State private var result: String?
    @State private var busy = false

    private var command: String {
        (["claude"] + ClaudeCodeProvider.registration).map {
            $0.contains(/[^A-Za-z0-9_\/.-]/)
                ? "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'" : $0
        }.joined(separator: " ")
    }

    var body: some View {
        let claude = ClaudeCodeProvider.locate(model.settings)
        Form {
            Section("Claude Code") {
                SettingPathField(
                    title: "Location", value: model.setting(\.claudePath),
                    prompt: "Find it automatically")
                if let claude {
                    Label("Found at \(claude.abbreviatingHome)", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Label(
                        model.settings.claudePath.isEmpty
                            ? "Not found. Reminders, commands and scripts work without it."
                            : "There is no program at that location.",
                        systemImage: "exclamationmark.triangle"
                    ).foregroundStyle(.orange)
                }
            }
            Section {
                Text(command).font(.body.monospaced()).textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    Button("Register") { if let claude { register(claude) } }.disabled(
                        claude == nil || busy)
                }
                if let result {
                    Text(result).font(.callout).textSelection(.enabled).fixedSize(
                        horizontal: false, vertical: true)
                }
            } header: {
                Text("Use Recall from Claude Code")
            } footer: {
                Text(
                    "Register runs the command above. Claude can then add and change tasks, but anything it adds that runs code waits for your approval here."
                ).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(
                    maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func register(_ claude: String) {
        busy = true
        Task {
            do {
                result =
                    "Registered. Start a new Claude Code session to use it.\n\(try await ClaudeCodeProvider.register(claude, settings: model.settings))"
            } catch { result = error.localizedDescription }
            busy = false
        }
    }
}

private struct DataSettings: View {
    @Environment(AppModel.self) private var model
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Form {
            Section("Database") {
                LabeledContent("Location") {
                    if let store = model.store {
                        PathText(path: store.directory.path.abbreviatingHome)
                    }
                }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Show in Finder") {
                        if let store = model.store {
                            NSWorkspace.shared.activateFileViewerSelecting([store.databaseURL])
                        }
                    }
                    Button("Move…", action: move)
                }
            }
            Section("Backup") {
                HStack {
                    Text("A backup holds tasks, settings and history, but not secrets.").font(
                        .callout
                    ).foregroundStyle(.secondary)
                    Spacer()
                    Button("Back up…", action: backup)
                    Button("Restore…", action: restore)
                }
                if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            }
            Section("Run history") {
                Stepper(
                    "Keep it for \(model.settings.logRetentionDays) days",
                    value: model.setting(\.logRetentionDays), in: 1...3650, step: 10)
                Stepper(
                    "Use up to \(model.settings.maxLogMegabytes) MB for all output",
                    value: model.setting(\.maxLogMegabytes), in: 10...5000, step: 10)
                Stepper(
                    "Keep the last \(model.settings.maxOutputKilobytes) KB of each run",
                    value: model.setting(\.maxOutputKilobytes), in: 64...16_384, step: 64)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(busy)
    }

    private func run(
        _ done: String, then: @escaping () -> Void = {},
        _ action: @escaping @Sendable (Store) throws -> Void
    ) {
        guard let store = model.store else { return }
        busy = true
        message = nil
        Task {
            do {
                try await Task.detached { try action(store) }.value
                message = done
                then()
            } catch { model.show(error) }
            busy = false
        }
    }

    private func move() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Move here"
        panel.message =
            "Recall makes a folder named Recall inside the folder you choose. The old copy stays where it is."
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        run(
            "Moved. Restart any open Claude Code sessions so they use the new location.",
            then: { model.open() }
        ) { try $0.relocate(to: chosen.appendingPathComponent("Recall", isDirectory: true)) }
    }

    private func backup() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue =
            "Recall \(Date().formatted(.iso8601.year().month().day())).sqlite"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("Backed up to \(url.path.abbreviatingHome)") { try $0.backup(to: url) }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.message = "Choose a Recall backup"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard
            model.confirm(
                "Replace everything with this backup?",
                "Your current tasks, settings and history are replaced by \(url.lastPathComponent). Approvals are cleared, so every command, script and AI task needs approving again before it runs.",
                button: "Restore")
        else { return }
        run("Restored. Approve your commands, scripts and AI tasks again before they can run.") {
            try $0.restore(from: url)
        }
    }
}
