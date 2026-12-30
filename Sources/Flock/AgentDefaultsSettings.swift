import FlockKit
import HerdrKit
import SwiftUI

/// The defaults of new sessions of one agent, edited in the user configuration of the agent. Selections and
/// submitted text are saved at once; permission changes ask first.
struct AgentDefaultsSettings: View {
    let provider: Provider
    let sessionStore: SessionCatalogStore
    let directories: [String]
    let writable: Bool
    /// A change starts another read of the files.
    let revision: Int
    @State private var defaults: AgentDefaults?

    var body: some View {
        Group {
            if let problem = defaults?.problem {
                Section { Text("Couldn’t read settings: \(problem)").foregroundStyle(.orange).textSelection(.enabled) }
            }
            section("New Sessions", ConfigurationField.fields(provider, permissions: false), confirms: false)
            section("Permissions", ConfigurationField.fields(provider, permissions: true), confirms: true)
        }
        .task(id: [String(revision)] + directories) { await load() }
    }

    private func load() async {
        let result = await AgentDefaults.load(provider, directories: directories)
        if !Task.isCancelled { defaults = result }
    }

    private func section(_ title: String, _ fields: [ConfigurationField], confirms: Bool) -> some View {
        Section {
            ForEach(fields, id: \.key) { field in
                row(field, confirms: confirms)
                if field.isClaudeWindow, let defaults { modelWindows(defaults) }
            }
            let permissions = Set(ConfigurationField.fields(provider, permissions: true).map(\.key))
            let overrides = (defaults?.overrides ?? []).filter { permissions.contains($0.field.key) == confirms }
            if !overrides.isEmpty { OverridesRow(provider: provider, overrides: overrides) }
            if !confirms, provider.canReload { OutdatedSessionsRow(provider: provider, sessionStore: sessionStore) }
        } header: {
            Text(title)
        } footer: {
            if !confirms { Text(applying) }
        }
    }

    private func row(_ field: ConfigurationField, confirms: Bool) -> some View {
        DefaultRow(provider: provider, field: field, value: defaults?.values[field.key] ?? .init(),
                   managed: defaults?.managed[field.key],
                   writable: writable && defaults != nil && defaults?.problem == nil, confirms: confirms) {
            await save($0, field)
        }
    }

    @ViewBuilder private func modelWindows(_ defaults: AgentDefaults) -> some View {
        if let problem = defaults.windowsProblem {
            Text("Couldn’t read model windows: \(problem)").foregroundStyle(.orange).textSelection(.enabled)
        } else if !defaults.windows.isEmpty {
            DisclosureGroup {
                ForEach(defaults.windows, id: \.key) { row($0, confirms: false) }
            } label: {
                LabeledContent("Windows by model") {
                    let custom = defaults.windows.count { defaults.values[$0.key]?.stored != nil }
                    Text(custom == 0 ? "None" : "\(custom) custom")
                }
            }
        }
    }

    private var applying: String {
        switch provider {
        case .claude: "Changes apply to new sessions. Reloading a session applies all of them except model and effort."
        case .codex: "Changes apply to new sessions. Reloading a session applies only the auto-compaction threshold."
        case .antigravity, .terminal: "Changes apply to new sessions."
        }
    }

    /// Returns why the value was not saved.
    private func save(_ value: String?, _ field: ConfigurationField) async -> String? {
        let previous = defaults?.values[field.key]?.stored
        do {
            _ = try await Task.detached { [provider] in
                try field.save(value, replacing: previous, provider: provider, to: provider.userConfiguration)
            }.value
            await load()
            await sessionStore.checkSettings()
            return nil
        } catch {
            let problem = "Couldn’t save setting: \(error.localizedDescription)"
            await load()
            return problem
        }
    }
}

/// Offers to reload the running sessions that started before the last change.
private struct OutdatedSessionsRow: View {
    let provider: Provider
    let sessionStore: SessionCatalogStore
    @State private var problem: String?
    @State private var busy = false

    private var sessions: [Catalog.Session] {
        sessionStore.catalog.openWorkspaces.flatMap(\.openSessions).filter {
            $0.provider == provider.rawValue && sessionStore.outdatedSettings.contains(PaneID(rawValue: $0.id))
        }
    }

    var body: some View {
        let sessions = sessions
        let idle = sessions.filter { ["idle", "done"].contains($0.status) }
        if !sessions.isEmpty {
            LabeledContent {
                if busy { ProgressView().controlSize(.small) }
                Button("Reload Idle Sessions") { reload(idle) }
                    .disabled(idle.isEmpty || busy)
                    .help(idle.isEmpty ? "All of these sessions are working" : idle.map(\.name).joined(separator: "\n"))
            } label: {
                Text(sessions.count == 1 ? "1 session uses older settings" : "\(sessions.count) sessions use older settings")
                if let problem { Text(problem).foregroundStyle(.orange) }
            }
        }
    }

    /// One after another: reloading Claude Code starts a process with its servers.
    private func reload(_ sessions: [Catalog.Session]) {
        busy = true
        problem = nil
        Task {
            for session in sessions {
                do { try await sessionStore.reload(session.id) } catch {
                    problem = "Couldn’t reload \(session.name): \(error.localizedDescription)"
                }
            }
            busy = false
        }
    }
}

private struct DefaultRow: View {
    private enum Choice: Hashable { case unset, value(String), custom }

    let provider: Provider
    let field: ConfigurationField
    let value: AgentDefaults.Value
    let managed: AgentDefaults.Value?
    let writable: Bool
    let confirms: Bool
    let save: (String?) async -> String?

    /// The selection until the file holds it.
    @State private var saving: Choice?
    @State private var confirming: Choice?
    @State private var editsCustom = false
    @State private var draft = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var stored: Choice { value.stored.map(Choice.value) ?? .unset }
    private var unsetLabel: String { field.windowModelID != nil ? "Inherit" : field.isClaudeWindow ? "Auto" : "Default" }
    private var suggestions: [String] { field.suggestions(provider).map(\.value) }
    private var options: [String] { field.choices.isEmpty ? suggestions : field.choices }

    var body: some View {
        if let managed {
            LabeledContent {
                Text(managed.stored.map { field.label($0, provider: provider) } ?? "Custom")
            } label: {
                Text(field.title)
                Text("Set by your organization")
            }
        } else if let unreadable = value.problem {
            LabeledContent { Text("Custom") } label: {
                Text(field.title)
                Text("Edit in Configuration Files: \(unreadable)")
            }
        } else if !writable {
            LabeledContent(field.title, value: value.stored.map { field.label($0, provider: provider) } ?? unsetLabel)
        } else {
            VStack(alignment: .leading) {
                if options.isEmpty { textField(field.title) } else { picker }
                if editsCustom { textField("Custom \(field.title.lowercased())") }
                if let problem { Text(problem).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .disabled(saving != nil)
            .onChange(of: value.stored, initial: true) { draft = value.stored ?? "" }
            .confirmationDialog(
                "Change \(field.title.lowercased()) for all \(provider.name) projects?",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible, presenting: confirming
            ) { choice in
                Button("Change") { commit(choice) }
            } message: { _ in
                Text("\(provider.name) may edit files or run commands without asking.")
            }
        }
    }

    private var picker: some View {
        Picker(selection: Binding(get: { editsCustom ? .custom : saving ?? stored }, set: { select($0) })) {
            Text(unsetLabel).tag(Choice.unset)
            Divider()
            ForEach(options, id: \.self) { Text(field.label($0, provider: provider)).tag(Choice.value($0)) }
            if let current = value.stored, !options.contains(current) {
                Text(field.label(current, provider: provider)).tag(Choice.value(current))
            }
            if field.choices.isEmpty {
                Divider()
                Text("Custom…").tag(Choice.custom)
            }
        } label: {
            Text(field.title)
            if let detail { Text(detail) }
        }
    }

    private var detail: String? {
        if field.isTerminalOnly(provider) { return "Terminal sessions only" }
        if field.windowModelID != nil {
            return value.stored == "auto" ? "Claude’s default for the model" : nil
        }
        if field.isClaudeWindow { return "For models without a window of their own" }
        return value.stored.flatMap(field.detail)
    }

    private func textField(_ title: String) -> some View {
        TextField(text: $draft, prompt: Text(unsetLabel)) {
            Text(title)
            if !editsCustom, let detail { Text(detail) }
        }
            .focused($focused)
            .onSubmit(submit)
            .onChange(of: focused) { if !focused { submit() } }
    }

    private func select(_ choice: Choice) {
        problem = nil
        editsCustom = choice == .custom
        if editsCustom {
            focused = true
        } else if choice != stored {
            if confirms { confirming = choice } else { commit(choice) }
        }
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let choice = text.isEmpty ? Choice.unset : .value(text)
        guard saving == nil, choice != stored else { return }
        commit(choice)
    }

    private func commit(_ choice: Choice) {
        saving = choice
        Task {
            let text: String? = if case .value(let text) = choice { text } else { nil }
            problem = await save(text)
            if problem == nil { editsCustom = false }
            saving = nil
        }
    }
}

/// Names the projects whose own files win over the user defaults.
private struct OverridesRow: View {
    let provider: Provider
    let overrides: [AgentDefaults.Override]
    @State private var shown = false

    private var projects: [URL] {
        Set(overrides.map(\.project)).sorted { $0.path < $1.path }
    }

    var body: some View {
        LabeledContent {
            Button("Show…") { shown = true }
                .popover(isPresented: $shown, arrowEdge: .trailing) { list }
        } label: {
            Label(projects.count == 1 ? "1 project uses its own settings" : "\(projects.count) projects use their own settings",
                  systemImage: "folder")
                .foregroundStyle(.secondary)
        }
    }

    private var list: some View {
        Form {
            ForEach(projects, id: \.self) { project in
                Section {
                    ForEach(overrides.filter { $0.project == project }) { item in
                        LabeledContent {
                            Text(item.value.stored.map { item.field.label($0, provider: provider) } ?? "Custom")
                            FileMenu(url: item.file, editable: true)
                        } label: {
                            Text(item.field.windowModelID == nil ? item.field.title : "Window for \(item.field.title)")
                            Text(item.file.lastPathComponent)
                        }
                    }
                } header: {
                    Text(project.lastPathComponent).help(project.path)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .frame(minHeight: 140, maxHeight: 420)
    }
}
