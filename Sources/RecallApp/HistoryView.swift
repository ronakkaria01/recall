import AppKit
import RecallCore
import SwiftUI

enum HistoryFilter: String, CaseIterable {
    case all = "All runs"
    case active = "In progress"
    case succeeded = "Succeeded"
    case failed = "Failed"
    case missed = "Missed or skipped"
    case cancelled = "Stopped"

    var statuses: [ExecutionStatus] {
        switch self {
        case .all: []
        case .active: [.queued, .running, .awaitingConfirmation]
        case .succeeded: [.succeeded]
        case .failed: [.failed, .timedOut, .interrupted]
        case .missed: [.missed, .skipped]
        case .cancelled: [.cancelled]
        }
    }
}

struct HistoryList: View {
    @Environment(AppModel.self) private var model
    @Binding var filter: HistoryFilter
    @State private var executions: [Execution]?

    private struct Query: Equatable { let filter: HistoryFilter, search: String, revision: Int }

    var body: some View {
        @Bindable var model = model
        List(executions ?? [], selection: $model.historySelection) { execution in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: execution.status.symbol).rowColour(execution.status.colour).frame(
                    width: 18
                ).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(execution.taskTitle).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(execution.statusLabel).font(.caption).rowColour(
                            execution.status.colour
                        ).fixedSize()
                    }
                    Text(execution.subtitle(now: model.now)).font(.caption).foregroundStyle(
                        .secondary
                    ).lineLimit(1)
                }
            }
            .padding(.vertical, 2)
        }
        .overlay {
            if executions?.isEmpty == true {
                if model.search.isEmpty {
                    ContentUnavailableView("No runs here", systemImage: "clock.arrow.circlepath")
                } else {
                    ContentUnavailableView.search(text: model.search)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Picker("Show", selection: $filter) {
                        ForEach(HistoryFilter.allCases, id: \.self) { Text($0.rawValue) }
                    }.fixedSize()
                    Spacer()
                    if executions?.count == Self.limit {
                        Text("Latest \(Self.limit)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            .background(.bar)
        }
        .navigationTitle("History")
        .task(id: Query(filter: filter, search: model.search, revision: model.revision)) {
            guard let store = model.store else { return }
            let filter = filter
            let search = model.search.trimmingCharacters(in: .whitespaces)
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled,
                let loaded = try? await Task.detached(operation: {
                    try store.executions(
                        statuses: filter.statuses, search: search, limit: Self.limit)
                }).value, !Task.isCancelled
            else { return }
            executions = loaded
        }
    }

    private nonisolated static let limit = 500
}

extension Execution {
    func subtitle(now: Date) -> String {
        let when =
            status == .queued && runAfter > now
            ? "Starts \(runAfter.friendly(now: now))"
            : (startedAt ?? scheduledAt).friendly(now: now)
        return [
            when, startedAt == nil || endedAt == nil ? nil : duration.map(durationText),
            triggerLabel, attempt > 1 ? "Attempt \(attempt)" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One run: what happened, its output, and what can be done about it.
struct ExecutionDetail: View {
    @Environment(AppModel.self) private var model
    let executionID: String
    @State private var execution: Execution?

    var body: some View {
        Group {
            if let execution {
                VStack(alignment: .leading, spacing: 12) {
                    Text(execution.taskTitle).font(.title2.weight(.semibold)).textSelection(
                        .enabled
                    ).lineLimit(3)
                    Form { ExecutionSummary(execution: execution) }.formStyle(.columns)
                    HStack {
                        if !execution.status.isFinished {
                            if execution.status == .awaitingConfirmation {
                                if model.task(execution.taskID)?.needsApproval == false {
                                    Button("Run") { model.perform { try $0.confirm(execution.id) } }
                                }
                                Button("Skip") { model.skip(execution) }
                            } else {
                                Button("Stop", systemImage: "stop.fill") {
                                    model.perform { try $0.cancel(execution.id) }
                                }.disabled(execution.cancelRequested)
                            }
                        } else if let task = model.task(execution.taskID) {
                            Button(
                                execution.status.isFailure ? "Retry" : "Run again",
                                systemImage: "arrow.clockwise"
                            ) { model.runNow(task.id) }.disabled(
                                task.needsApproval || model.active(task) != nil)
                        }
                        if model.task(execution.taskID) != nil {
                            Button("Open task") { model.reveal(execution.taskID) }
                        } else {
                            Text("The task has been deleted.").foregroundStyle(.secondary)
                        }
                    }
                    if execution.taskType != .reminder {
                        OutputView(execution: execution, fills: true)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Color.clear
            }
        }
        .task(id: model.revision) {
            guard let store = model.store else { return }
            let id = executionID
            execution = try? await Task.detached { try store.execution(id) }.value
        }
    }
}

struct ExecutionSummary: View {
    @Environment(AppModel.self) private var model
    let execution: Execution

    var body: some View {
        LabeledContent("Result") {
            Label(execution.statusLabel, systemImage: execution.status.symbol).foregroundStyle(
                execution.status.colour)
        }
        LabeledContent(
            execution.startedAt == nil ? "Was due" : "Started",
            value: (execution.startedAt ?? execution.scheduledAt).friendly(now: model.now))
        if execution.startedAt != nil, execution.endedAt != nil, let duration = execution.duration {
            LabeledContent("Took", value: durationText(duration))
        }
        LabeledContent(
            "Trigger",
            value: execution.triggerLabel
                + (execution.attempt > 1 ? ", attempt \(execution.attempt)" : ""))
        if let code = execution.exitCode, code >= 0 {
            LabeledContent("Exit code", value: "\(code)")
        }
        if let error = execution.error {
            LabeledContent("Reason") {
                Text(error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A run inside the task's own page. Its output is only read once it is opened.
struct ExecutionDisclosure: View {
    @Environment(AppModel.self) private var model
    let execution: Execution
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let error = execution.error {
                    Text(error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if execution.taskType != .reminder, execution.startedAt != nil {
                    OutputView(execution: execution, fills: false)
                } else if execution.error == nil {
                    Text("No output").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Label(execution.statusLabel, systemImage: execution.status.symbol).foregroundStyle(
                    execution.status.colour)
                Spacer()
                Text(execution.subtitle(now: model.now)).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(.rect)
            .onTapGesture { expanded.toggle() }
        }
    }
}

struct OutputView: View {
    @Environment(AppModel.self) private var model
    let execution: Execution
    /// Fill the space on offer, or use a fixed height inside a scrolling page.
    let fills: Bool
    @State private var output: ExecutionOutput?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let output {
                if output.stdout.isEmpty, output.stderr.isEmpty {
                    Text(execution.status == .running ? "No output yet" : "No output")
                        .foregroundStyle(.secondary)
                }
                if !output.stdout.isEmpty { stream("Output", output.stdout) }
                if !output.stderr.isEmpty { stream("Errors", output.stderr) }
                if !(output.stdout.isEmpty && output.stderr.isEmpty) {
                    Button("Copy output", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            [output.stdout, output.stderr].filter { !$0.isEmpty }.joined(
                                separator: "\n"), forType: .string)
                    }
                    .controlSize(.small)
                }
            }
            if fills { Spacer(minLength: 0) }
        }
        // Follows a live run, reads once more when it ends, then leaves it alone.
        .task(id: execution.status.isFinished ? -1 : model.revision) {
            guard let store = model.store else { return }
            let id = execution.id
            let latest = try? await Task.detached { try store.output(id) }.value
            if latest != output { output = latest }
        }
    }

    private func stream(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            LogText(text: text).frame(
                minHeight: 60, idealHeight: 160, maxHeight: fills ? .infinity : 160
            ).greyBox()
        }
    }
}

/// AppKit's text view, because SwiftUI's Text becomes slow with a megabyte of log. Also brings Cmd-F.
private struct LogText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.drawsBackground = false
            view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 4, height: 6)
            view.usesFindBar = true
            view.setAccessibilityLabel("Output")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let first = view.string.isEmpty
        let atEnd = scroll.contentView.bounds.maxY >= view.frame.height - 20
        view.string = text
        // Follow a live log only while the reader is already at the end of it.
        if !first, atEnd { view.scrollToEndOfDocument(nil) }
    }
}
