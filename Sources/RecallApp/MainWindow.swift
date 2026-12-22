import RecallCore
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @State private var historyFilter = HistoryFilter.all

    var body: some View {
        @Bindable var model = model
        if let problem = model.problem, model.store == nil || !model.loaded {
            ContentUnavailableView {
                Label(
                    "Recall cannot open its database",
                    systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text(problem).textSelection(.enabled)
            } actions: {
                Button("Try again") { model.open() }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([
                        (try? Config.dataDirectory()) ?? Config.home
                    ])
                }
            }
            .frame(minWidth: 520, minHeight: 360)
        } else {
            NavigationSplitView {
                Sidebar().navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 280)
            } content: {
                Group {
                    if model.sidebar == .history {
                        HistoryList(filter: $historyFilter)
                    } else {
                        TaskList(item: model.sidebar ?? .activity)
                    }
                }
                .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 560)
                .toolbar { toolbar }
            } detail: {
                Group {
                    if model.sidebar == .history {
                        if let id = model.historySelection {
                            ExecutionDetail(executionID: id).id(id)
                        } else {
                            ContentUnavailableView(
                                "No run selected", systemImage: "clock.arrow.circlepath")
                        }
                    } else if let task = model.task(model.selection) {
                        TaskDetail(task: task).id(task.id)
                    } else {
                        ContentUnavailableView(
                            model.selection == nil || !model.loaded
                                ? "No task selected" : "That task no longer exists",
                            systemImage: "checklist")
                    }
                }
                .navigationSplitViewColumnWidth(min: 380, ideal: 500)
            }
            .searchable(
                text: $model.search, placement: .toolbar,
                prompt: model.sidebar == .history ? "Search history" : "Search tasks"
            )
            .task(id: SearchKey(text: model.search, revision: model.revision)) {
                await model.runSearch()
            }
            .sheet(item: $model.sheet) { sheet in
                switch sheet {
                case .capture: QuickCaptureSheet()
                case .editor(let request): TaskEditor(request: request, settings: model.settings)
                case .reschedule(let task): RescheduleSheet(task: task)
                case .snooze(let task): SnoozeSheet(task: task)
                }
            }
            .frame(minWidth: 900, minHeight: 480)
        }
    }

    private struct SearchKey: Equatable { let text: String, revision: Int }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem {
            Button("New task", systemImage: "plus") { model.newTask() }.help("New task (⇧⌘N)")
        }
        ToolbarItem { PauseSchedulerButton(model: model) }
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Label("Activity", systemImage: "tray.full").badge(model.waitingCount).tag(
                SidebarItem.activity)
            Section("Tasks") {
                Label("All", systemImage: "checklist").tag(SidebarItem.all)
                Label("Reminders", systemImage: TaskType.reminder.symbol).tag(
                    SidebarItem.type(.reminder))
                Label("Commands", systemImage: TaskType.command.symbol).tag(
                    SidebarItem.type(.command))
                Label("Scripts", systemImage: TaskType.script.symbol).tag(SidebarItem.type(.script))
                Label("AI tasks", systemImage: TaskType.ai.symbol).tag(SidebarItem.type(.ai))
            }
            Section("Status") {
                Label("Recurring", systemImage: "repeat").tag(SidebarItem.recurring)
                Label("Paused", systemImage: "pause.circle").tag(SidebarItem.paused)
                Label("Failed", systemImage: "xmark.circle").tag(SidebarItem.failed)
                Label("Completed", systemImage: "checkmark.circle").tag(SidebarItem.completed)
                Label("History", systemImage: "clock.arrow.circlepath").tag(SidebarItem.history)
            }
            if !model.categories.isEmpty {
                Section("Categories") {
                    ForEach(model.categories, id: \.self) {
                        Label($0, systemImage: "tag").tag(SidebarItem.category($0))
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if model.notificationsBlocked { NotificationsOffNotice().padding(.horizontal, 16) }
                statusLine
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        if let status = model.status {
            let state = SchedulerState(status)
            SettingsLink {
                HStack(spacing: 6) {
                    Circle().fill(state.colour).frame(width: 7, height: 7)
                    Text("Scheduler \(state.label.lowercased())").font(.caption).foregroundStyle(
                        .secondary)
                    Spacer()
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .help(
                status.lastHeartbeat.map {
                    "Last checked in \($0.relative(to: model.now)). Click to open Settings."
                } ?? "The background scheduler has never run. Click to open Settings.")
        }
    }
}
