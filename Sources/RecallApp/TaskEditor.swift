import RecallCore
import SwiftUI

struct TaskEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: EditorRequest
    @State private var draft: TaskDraft
    @State private var showsOptions: Bool
    @State private var error: String?
    @State private var saving = false
    @FocusState private var titleFocused: Bool

    init(request: EditorRequest, settings: AppSettings) {
        self.request = request
        _draft = State(initialValue: TaskDraft(request.task, settings: settings))
        // Anything out of the ordinary is shown straight away instead of hiding behind the disclosure triangle.
        _showsOptions = State(
            initialValue: request.task.options
                != .defaults(for: request.task.type, settings: settings))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let note = request.note {
                    Section {
                        Label(note, systemImage: "text.badge.checkmark").foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let warning = request.warning {
                    Section {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                basics
                if draft.type != .reminder {
                    Section {
                        action
                    } header: {
                        Text("What it runs")
                    } footer: {
                        Text(approvalNote).font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading).frame(
                                maxWidth: .infinity, alignment: .leading)
                    }
                    if hasHidden {
                        Section("Hidden characters found") {
                            ActionDetails(task: draft.task, settings: model.settings)
                        }
                    }
                }
                if draft.type == .command || draft.type == .script {
                    EnvironmentEditor(variables: $draft.variables, taskID: request.task.id)
                }
                Section("Schedule") {
                    ScheduleEditor(schedule: $draft.schedule, taskID: request.task.id)
                    condition
                }
                Section {
                    DisclosureGroup(
                        draft.type == .reminder ? "Options" : "Execution", isExpanded: $showsOptions
                    ) { OptionsEditor(options: $draft.options, type: draft.type) }
                }
            }
            .formStyle(.grouped)
            SheetFooter(
                error: error, action: request.isNew ? "Add task" : "Save", disabled: saving,
                perform: save)
        }
        .frame(width: 600, height: 680)
        .onAppear { titleFocused = draft.title.isEmpty }
        .onChange(of: draft.type) {
            if request.isNew {
                draft.options = .defaults(for: draft.type, settings: model.settings)
            }
        }
        .interactiveDismissDisabled()
    }

    private var approvalNote: String {
        if request.isNew { return "Adding this task here approves it to run. Check every field." }
        return request.task.needsApproval
            ? "Saving does not approve this task. You approve it afterwards, on its page."
            : "Saving also approves your changes."
    }

    private var hasHidden: Bool { Visible.hasHidden(draft.action) }

    @ViewBuilder private var basics: some View {
        Section(request.isNew ? "New task" : "Edit task") {
            TextField("Title", text: $draft.title, prompt: Text("What needs doing?")).focused(
                $titleFocused)
            Picker("Type", selection: $draft.type) {
                ForEach(TaskType.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol) }
            }
            MultilineField(title: "Notes", text: $draft.notes, height: 48)
            LabeledContent("Category") {
                HStack {
                    TextField("Category", text: $draft.category, prompt: Text("None"))
                        .labelsHidden()
                    if !model.categories.isEmpty {
                        Menu("Existing categories", systemImage: "chevron.down") {
                            ForEach(model.categories, id: \.self) { name in
                                Button(name) { draft.category = name }
                            }
                        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                            .fixedSize().help("Existing categories")
                    }
                }
            }
            TextField("Tags", text: $draft.tags, prompt: Text("Separated by commas"))
        }
    }

    @ViewBuilder private var action: some View {
        switch draft.type {
        case .reminder: EmptyView()
        case .command: command
        case .script: script
        case .ai: ai
        case .openApp:
            PathField(
                title: "App", path: $draft.app, prompt: "Notes, or /Applications/Notes.app",
                start: "/Applications")
        case .openURL:
            LabeledContent("Address") {
                TextField("Address", text: $draft.url, prompt: Text("https://example.com"))
                    .labelsHidden()
            }
        case .file:
            Picker("Do this", selection: $draft.file.operation) {
                ForEach(FileOperation.allCases, id: \.self) { Text($0.label) }
            }
            PathField(
                title: draft.file.operation == .createFolder ? "New folder" : "File or folder",
                path: $draft.file.path, folders: true)
            if draft.file.operation.needsDestination {
                PathField(
                    title: "To", path: $draft.file.destination.orEmpty, folders: true, files: false)
            }
        }
    }

    @ViewBuilder private var command: some View {
        Picker("Run", selection: $draft.usesShell) {
            Text("A program").tag(false)
            Text("In a shell").tag(true)
        }
        .pickerStyle(.segmented)
        if draft.usesShell {
            Picker("Shell", selection: $draft.shell) {
                ForEach(["/bin/zsh", "/bin/bash", "/bin/sh"], id: \.self) { Text($0) }
            }
            MultilineField(
                title: "Command", text: $draft.shellCommand, monospaced: true, height: 72)
        } else {
            ForEach($draft.steps) { $step in
                VStack(alignment: .leading, spacing: 8) {
                    if draft.steps.count > 1 {
                        HStack {
                            Text("Step \((draft.steps.firstIndex { $0.id == step.id } ?? 0) + 1)")
                                .font(.headline)
                            Spacer()
                            Button("Remove step") { draft.steps.removeAll { $0.id == step.id } }
                                .buttonStyle(.borderless)
                        }
                    }
                    PathField(title: "Program", path: $step.program, prompt: "git or /usr/bin/git")
                    WordList(words: $step.arguments, noun: "Argument", prompt: "Empty argument")
                }
            }
            Button("Add step", systemImage: "plus") { draft.steps.append(TaskDraft.Step()) }
                .buttonStyle(.borderless)
            hint(
                "Give the program a full path or a plain name such as git. Arguments are passed exactly as typed, one per field, with no quotes. Steps run in order and stop at the first failure."
            )
        }
        PathField(
            title: "In folder", path: $draft.workingDirectory,
            prompt: "\(model.settings.defaultWorkingDirectory) (default)", folders: true,
            files: false)
    }

    @ViewBuilder private var script: some View {
        PathField(title: "Script", path: $draft.scriptPath, prompt: "~/Scripts/backup.sh").onChange(
            of: draft.scriptPath
        ) { draft.interpreter = ScriptAction.guess(draft.scriptPath) }
        Picker("Run with", selection: $draft.interpreter) {
            ForEach(Interpreter.allCases, id: \.self) { Text($0.label) }
        }
        WordList(words: $draft.scriptArguments, noun: "Argument", prompt: "Empty argument")
        PathField(
            title: "In folder", path: $draft.workingDirectory,
            prompt: "The script's folder (default)", folders: true, files: false)
    }

    @ViewBuilder private var ai: some View {
        MultilineField(title: "Prompt", text: $draft.ai.prompt, height: 96)
        PathField(
            title: "In folder", path: $draft.ai.workingDirectory, prompt: "~/Projects/my-app",
            folders: true, files: false)
        WordList(words: $draft.folders, noun: "Extra folder", prompt: "~/Documents")
        Picker("Claude may", selection: $draft.ai.access) {
            ForEach(AIAccess.allCases, id: \.self) { Text($0.label) }
        }
        if draft.ai.access == .custom {
            WordList(words: $draft.tools, noun: "Tool", prompt: "Bash(git status)")
            hint(
                "Read, Glob, Grep, Edit, Write, or one exact command such as Bash(git status). Wildcards are not accepted."
            )
        }
        Toggle("Search and read the web", isOn: $draft.ai.webAccess)
        if draft.ai.webAccess || draft.ai.access != .readOnly {
            hint(
                "Choose project folders. A task that can change files, run commands or use the web cannot have your whole home folder, hidden folders or ~/Library."
            )
        }
        Toggle("Read my Recall tasks", isOn: $draft.ai.recallAccess)
        LabeledContent("Model") {
            TextField("Model", text: $draft.ai.model.orEmpty, prompt: Text("Default"))
                .labelsHidden()
        }
        LabeledContent("Save result to") {
            TextField(
                "Save result to", text: $draft.ai.outputPath.orEmpty,
                prompt: Text("Optional, for example ~/Documents/report.md")
            ).labelsHidden().font(.body.monospaced())
        }
    }

    @ViewBuilder private var condition: some View {
        Toggle(
            "Only run if a file exists or is missing",
            isOn: Binding {
                draft.condition != nil
            } set: {
                draft.condition = $0 ? FileCondition(kind: .exists, path: "") : nil
            })
        if let condition = draft.condition {
            Picker(
                "Check that it",
                selection: Binding {
                    condition.kind
                } set: {
                    draft.condition?.kind = $0
                }
            ) {
                Text("Exists").tag(FileCondition.Kind.exists)
                Text("Does not exist").tag(FileCondition.Kind.missing)
            }
            PathField(
                title: "File or folder",
                path: Binding {
                    draft.condition?.path ?? ""
                } set: {
                    draft.condition?.path = $0
                }, folders: true)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
    }

    private func save() {
        guard let store = model.store else { return }
        // The fingerprint of what the editor opened with. If Claude has changed the task since, the save is refused instead of approving something unseen.
        let draft = draft
        let isNew = request.isNew
        let id = request.task.id
        let opened = request.task.approvalHash
        do {
            try draft.task.validate()
        } catch {
            self.error = error.localizedDescription
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                _ = try await Task.detached {
                    isNew
                        ? try store.create(draft.task, by: .user)
                        : try store.update(id, by: .user, expecting: opened) {
                            draft.apply(to: &$0)
                        }
                }.value
            } catch {
                self.error = error.localizedDescription
                return
            }
            dismiss()
            if isNew {
                model.selection = id
                if model.sidebar == .history { model.sidebar = .activity }
            }
            do {
                try await Task.detached {
                    for secret in draft.newSecrets {
                        try Secrets.storeViaRunner(
                            taskID: id, name: secret.name, value: secret.value)
                    }
                }.value
            } catch { model.show(error, title: "The task was saved, but a secret was not") }
        }
    }
}

private struct EnvironmentEditor: View {
    @Binding var variables: [TaskDraft.Variable]
    let taskID: String

    var body: some View {
        Section("Environment variables") {
            ForEach($variables) { $variable in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        TextField("Name", text: $variable.name, prompt: Text("NAME")).labelsHidden()
                            .font(.body.monospaced()).frame(width: 150)
                        if variable.secret {
                            SecureField(
                                "Value", text: $variable.value, prompt: Text("Type a new value")
                            ).labelsHidden()
                        } else {
                            TextField("Value", text: $variable.value, prompt: Text("Value"))
                                .labelsHidden().font(.body.monospaced())
                        }
                        Toggle("Secret", isOn: $variable.secret).toggleStyle(.checkbox)
                        Button("Remove variable", systemImage: "minus.circle") {
                            variables.removeAll { $0.id == variable.id }
                        }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove variable")
                    }
                    if variable.secret, !variable.name.isEmpty, variable.value.isEmpty {
                        SecretState(taskID: taskID, name: variable.name)
                    }
                }
            }
            Button("Add variable", systemImage: "plus") { variables.append(TaskDraft.Variable()) }
                .buttonStyle(.borderless)
        }
    }
}

private struct OptionsEditor: View {
    @Binding var options: TaskOptions
    let type: TaskType

    private var policies: [MissedPolicy] {
        type == .reminder
            ? [.run, .skip, .withinWindow]
                + (options.missedPolicy == .ask || options.missedPolicy == .notify
                    ? [options.missedPolicy] : []) : MissedPolicy.allCases
    }

    var body: some View {
        Toggle(type == .reminder ? "Show a notification" : "Notifications", isOn: $options.notify)
        if type == .reminder {
            Toggle(
                "Keep reminding me until I complete it",
                isOn: Binding {
                    options.followUpMinutes != nil
                } set: {
                    options.followUpMinutes = $0 ? 1440 : nil
                })
            if options.followUpMinutes != nil {
                IntervalField(
                    "Remind again every",
                    value: Binding {
                        options.followUpMinutes ?? 1440
                    } set: {
                        options.followUpMinutes = $0
                    }, scale: .minutes)
            }
        } else {
            if options.notify {
                Toggle("Notify me when it succeeds", isOn: $options.notifyOnSuccess)
                Toggle("Notify me when it fails", isOn: $options.notifyOnFailure)
            }
            Toggle("Ask me before each run", isOn: $options.confirmEachRun)
            IntervalField("Stop it after", value: $options.timeoutSeconds, scale: .seconds)
            Stepper(
                "Retry if it fails: \(options.maxRetries == 0 ? "never" : options.maxRetries == 1 ? "once" : "\(options.maxRetries) times")",
                value: $options.maxRetries, in: 0...20)
            if options.maxRetries > 0 {
                IntervalField(
                    "First retry after", value: $options.retryDelaySeconds, scale: .seconds)
            }
        }
        Picker("If the Mac was off or asleep", selection: $options.missedPolicy) {
            ForEach(policies, id: \.self) { Text($0.label) }
        }
        if options.missedPolicy == .withinWindow {
            IntervalField(
                "Run it if less late than", value: $options.missedWindowMinutes, scale: .minutes)
        }
    }
}
