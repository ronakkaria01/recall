import RecallCore
import SwiftUI

struct TaskList: View {
    @Environment(AppModel.self) private var model
    let item: SidebarItem

    private var title: String {
        switch item {
        case .activity: "Activity"
        case .all: "All tasks"
        case .type(.reminder): "Reminders"
        case .type(.command): "Commands"
        case .type(.script): "Scripts"
        case .type(let type): "\(type.label)s"
        case .recurring: "Recurring"
        case .paused: "Paused"
        case .failed: "Failed"
        case .completed: "Completed"
        case .history: "History"
        case .category(let name): name
        }
    }

    var body: some View {
        @Bindable var model = model
        let groups = model.groups(for: item)
        List(selection: $model.selection) {
            ForEach(groups, id: \.section) { group in
                Section(item == .completed ? "Completed" : group.section.rawValue) {
                    ForEach(group.tasks) { TaskRow(task: $0) }
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let task = model.task(ids.first) { TaskActions(model: model, task: task) }
        } primaryAction: { ids in
            if let task = model.task(ids.first) {
                model.present(.editor(EditorRequest(task: task, isNew: false)))
            }
        }
        .onDeleteCommand { if let task = model.task(model.selection) { model.delete(task) } }
        .overlay { if groups.isEmpty, model.loaded { empty } }
        .navigationTitle(title)
    }

    @ViewBuilder private var empty: some View {
        if model.matches != nil {
            ContentUnavailableView.search(text: model.search)
        } else {
            switch item {
            case .activity, .all:
                ContentUnavailableView {
                    Label("Nothing to do", systemImage: "checkmark.circle")
                } description: {
                    Text("Add a reminder, or schedule a command, script or Claude task.")
                } actions: {
                    Button("New task") { model.newTask() }
                    Button("Quick capture") { model.present(.capture) }
                }
            case .failed: ContentUnavailableView("No failed tasks", systemImage: "checkmark.circle")
            default: ContentUnavailableView("No tasks here", systemImage: "tray")
            }
        }
    }
}

struct TaskRow: View {
    @Environment(AppModel.self) private var model
    let task: RecallTask

    var body: some View {
        let section = model.section(of: task)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: task.type.symbol).foregroundStyle(.secondary).frame(width: 18)
                .accessibilityLabel(task.type.label)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(task.title).lineLimit(1).strikethrough(
                        task.status == .completed, color: .secondary)
                    Spacer(minLength: 4)
                    Text(status(section).text).font(.caption).rowColour(status(section).colour)
                        .fixedSize()
                    markers
                }
                Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// Timing first, because it is the reason to look at the list at all.
    private var details: String {
        [model.timing(task), model.recurrence(task), task.category].compactMap { $0 }.joined(
            separator: " · ")
    }

    private func status(_ section: TaskSection) -> (text: String, colour: Color) {
        switch section {
        case .needsYou: (task.needsApproval ? "Needs approval" : "Run it?", .orange)
        case .overdue: ("Overdue", .red)
        case .running: ("Running", .accentColor)
        case .failed:
            (task.lastStatus?.label ?? "Not scheduled", task.lastStatus?.colour ?? .secondary)
        case .today, .upcoming, .paused, .completed:
            task.lastStatus?.isFailure == true ? ("Last run failed", .red) : ("", .secondary)
        }
    }

    private var markers: some View {
        HStack(spacing: 5) {
            if !task.options.notify {
                Image(systemName: "bell.slash").help("Notifications are off").accessibilityLabel(
                    "Notifications are off")
            }
            if task.type != .reminder {
                if task.options.confirmEachRun {
                    Image(systemName: "hand.raised").help("Asks before each run")
                        .accessibilityLabel("Asks before each run")
                } else {
                    Image(systemName: "bolt").help("Runs automatically").accessibilityLabel(
                        "Runs automatically")
                }
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}
