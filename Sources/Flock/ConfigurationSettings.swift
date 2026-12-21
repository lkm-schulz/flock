import AgentKit
import AppKit
import FlockKit
import SwiftUI

struct ConfigurationSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    let page: AgentPreferencesPage
    @State private var revision = 0
    @State private var sources: [ConfigurationSource] = []
    @State private var loading = true

    var body: some View {
        Section {
            Button("Refresh") { loading = true; revision += 1 }.disabled(loading)
            if loading { ProgressView().controlSize(.small) }
            if !loading && sources.isEmpty { Text("No instruction or memory files found").foregroundStyle(.secondary) }
        } footer: {
            if page == .defaults || page == .permissions {
                Text("User defaults apply across workspaces. Project settings, policies, and session choices can override them. Start a new session after editing.")
            } else if page == .instructions {
                Text("Files on disk. The agent decides which instructions to load.")
            }
        }
        .task(id: revision) {
            loading = true
            let result = await ConfigurationSource.load(provider: provider, directory: directory, page: page)
            guard !Task.isCancelled else { return }
            sources = result
            loading = false
        }
        if !loading {
            ForEach(sources, id: \.url) { source in
                Section {
                    LabeledContent {
                        if source.exists {
                            ConfigurationFileActions(url: source.url, editable: writable && source.scope != "Managed")
                        } else {
                            Text("No file").foregroundStyle(.secondary)
                        }
                    } label: {
                        Text(source.url.path).font(.caption).textSelection(.enabled)
                    }
                    if let error = source.problem {
                        Text("Couldn't read settings: \(error)").foregroundStyle(.orange)
                    } else {
                        ForEach(source.values, id: \.field.key) { item in
                            ConfigurationRow(provider: provider, item: item, writable: source.user && writable,
                                             permissions: page == .permissions)
                        }
                    }
                } header: {
                    Text(source.scope)
                }
            }
        }
    }
}

private struct ConfigurationSource: Sendable {
    struct Value: Sendable {
        let field: ConfigurationField
        var value: String?
        var problem: String?
    }

    let url: URL
    let scope: String
    let user: Bool
    var exists = true
    var values: [Value] = []
    var problem: String?

    @concurrent static func load(provider: Provider, directory: String, page: AgentPreferencesPage) async -> [Self] {
        var results = [Self]()
        let root = URL(filePath: directory)
        let home = provider.configurationHome
        var seen = Set<URL>()
        func append(_ url: URL, scope: String, user: Bool = false) {
            let exists = FileManager.default.fileExists(atPath: url.path)
            guard exists || user, seen.insert(url.standardizedFileURL).inserted else { return }
            var source = Self(url: url, scope: scope, user: user, exists: exists)
            if page == .defaults || page == .permissions {
                do {
                    let data = try ConfigFile.contents(of: url)
                    for field in ConfigurationField.fields(provider, permissions: page == .permissions) {
                        do {
                            let value = try field.read(from: data, provider: provider)
                            if user || value != nil { source.values.append(Value(field: field, value: value)) }
                        } catch {
                            source.values.append(Value(field: field, problem: error.localizedDescription))
                        }
                    }
                } catch { source.problem = error.localizedDescription }
            }
            results.append(source)
        }
        if page == .instructions {
            let paths: [String]
            switch provider {
            case .claude:
                for path in ["CLAUDE.md", "rules", "projects"] {
                    append(home.appending(path: path), scope: path == "projects" ? "Project memory folders" : "User")
                }
                paths = ["CLAUDE.md", "CLAUDE.local.md", ".claude/CLAUDE.md", ".claude/rules"]
            case .codex:
                for path in ["AGENTS.override.md", "AGENTS.md", "memories"] {
                    append(home.appending(path: path), scope: "User")
                }
                paths = ["AGENTS.override.md", "AGENTS.md"]
            case .antigravity:
                append(home.appending(path: "GEMINI.md"), scope: "User")
                paths = ["GEMINI.md", "AGENTS.md", ".agents/rules"]
            case .terminal: return []
            }
            var folder = root.standardizedFileURL
            while folder.path != "/" {
                for path in paths { append(folder.appending(path: path), scope: "Project") }
                if provider == .codex && FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) { break }
                folder.deleteLastPathComponent()
            }
        } else {
            append(provider.userConfiguration, scope: "User", user: true)
            switch provider {
            case .claude:
                append(root.appending(path: ".claude/settings.json"), scope: "Project")
                append(root.appending(path: ".claude/settings.local.json"), scope: "Local")
                append(URL(filePath: "/Library/Application Support/ClaudeCode/managed-settings.json"), scope: "Managed")
            case .codex:
                for folder in Provider.projectDirectories(from: root) {
                    append(folder.appending(path: ".codex/config.toml"), scope: "Project")
                }
            case .antigravity, .terminal: break
            }
        }
        return results
    }
}

private struct ConfigurationRow: View {
    let provider: Provider
    let item: ConfigurationSource.Value
    let writable: Bool
    let permissions: Bool
    @State private var draft: String?
    @State private var confirm = false
    @State private var problem: String?
    @State private var saved: String?
    @State private var saving = false
    @State private var changed = false

    init(provider: Provider, item: ConfigurationSource.Value, writable: Bool, permissions: Bool) {
        self.provider = provider
        self.item = item
        self.writable = writable
        self.permissions = permissions
        _saved = State(initialValue: item.value)
        _draft = State(initialValue: item.value)
    }

    var body: some View {
        if let error = item.problem {
            Text("Couldn't read \(item.field.title.lowercased()): \(error)").foregroundStyle(.orange)
        } else if !writable {
            LabeledContent(item.field.title, value: item.value ?? "Inherited")
        } else {
            VStack(alignment: .leading) {
                if item.field.choices.isEmpty {
                    TextField(item.field.title, text: Binding(get: { draft ?? "" }, set: { value in
                        draft = value.isEmpty ? nil : value
                    }), prompt: Text("Inherited"))
                } else {
                    Picker(item.field.title, selection: $draft) {
                        Text("Inherited").tag(String?.none)
                        if let saved, !item.field.choices.contains(saved) {
                            Text(saved).tag(saved)
                        }
                        ForEach(item.field.choices, id: \.self) { option in
                            Text(label(option)).tag(option)
                        }
                    }
                }
                if let problem { Text(problem).foregroundStyle(.orange) }
                if draft != saved || saved != nil || changed {
                    HStack {
                        if saved != nil { Button("Reset") { draft = nil }.disabled(draft == nil) }
                        Spacer()
                        if draft != saved {
                            Button("Cancel") { draft = saved }
                            Button("Save") {
                                if permissions { confirm = true } else { save() }
                            }
                        } else if changed {
                            Text("Saved for new sessions").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .buttonStyle(.borderless)
            .disabled(saving)
            .confirmationDialog("Change \(item.field.title.lowercased()) for all \(provider.name) workspaces?",
                                isPresented: $confirm, titleVisibility: .visible) {
                Button("Save") { save() }
            } message: {
                Text("Permission changes can allow automatic tool calls or file edits.")
            }
        }
    }

    private func label(_ option: String) -> String {
        switch option {
        case "true": "On"
        case "false": "Off"
        case "": "Ask before edits"
        case "acceptEdits": "Accept edits"
        case "dontAsk": "Don’t ask"
        default: option.replacingOccurrences(of: "-", with: " ").localizedCapitalized
        }
    }

    private func save() {
        saving = true
        let newValue = draft?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = provider.userConfiguration
        Task {
            do {
                try await Task.detached { [field = item.field, saved, provider] in
                    try field.save(newValue, replacing: saved, provider: provider, to: url)
                }.value
                problem = nil
                draft = newValue
                saved = newValue
                changed = true
            } catch {
                problem = "Couldn't save setting: \(error.localizedDescription)"
            }
            saving = false
        }
    }
}

struct ConfigurationFileActions: View {
    let url: URL
    let editable: Bool
    @State private var error: String?

    var body: some View {
        VStack(alignment: .trailing) {
            HStack {
                if editable, ["json", "toml", "md"].contains(url.pathExtension),
                   let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
                    Button("Edit in TextEdit") {
                        error = nil
                        Task {
                            do {
                                _ = try await NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init())
                            } catch {
                                self.error = "Couldn't open file: \(error.localizedDescription)"
                            }
                        }
                    }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .buttonStyle(.borderless)
            if let error { Text(error).foregroundStyle(.orange) }
        }
    }
}
