import AppKit
import FlockKit
import SwiftUI

struct ExtensionSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool

    var body: some View {
        ExtensionSections(provider: provider, directory: directory, writable: writable)
            .id([provider.rawValue, directory])
    }
}

private struct ExtensionSections: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    @State private var plugins: [InstalledPlugin] = []
    @State private var sources: [ExtensionSource] = []
    @State private var loading = true
    @State private var running = false
    @State private var problem: String?
    @State private var selector = ""
    @State private var scope = "user"
    @State private var pending: Change?
    @State private var revision = 0

    private struct Change: Identifiable {
        let action: InstalledPlugin.Action
        let selector: String
        let scope: String?
        var id: String { selector }
    }

    var body: some View {
        Section {
            HStack {
                if loading || running { ProgressView().controlSize(.small) }
                if !loading && plugins.isEmpty && problem == nil {
                    Text("No plugins reported").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") { revision += 1 }.disabled(loading || running)
            }
            if writable {
                Menu("Inspect in Terminal") {
                    inspect("Installed plugins", ["plugin", "list"])
                    if provider != .antigravity {
                        inspect("Marketplaces", ["plugin", "marketplace", "list"])
                    } else {
                        inspect("Available agents", ["agent"])
                    }
                }
            }
            if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            ForEach(plugins.indices, id: \.self) { index in
                let plugin = plugins[index]
                LabeledContent {
                    if writable && plugin.scope != "managed" {
                        Menu("Manage") {
                            if provider != .codex, let enabled = plugin.enabled {
                                action(enabled ? .disable : .enable, plugin)
                            }
                            if provider == .claude { action(.update, plugin) }
                            action(.remove, plugin)
                        }.disabled(loading || running)
                    }
                } label: {
                    Text(plugin.selector).textSelection(.enabled)
                    Text([plugin.scope, plugin.version, plugin.enabled.map { $0 ? "Enabled" : "Disabled" }]
                        .compactMap { $0 }.joined(separator: " · "))
                }
            }
            if writable {
                TextField("Plugin", text: $selector, prompt: Text("name@marketplace"))
                if provider == .claude {
                    Picker("Install for", selection: $scope) {
                        Text("User").tag("user")
                        Text("Project").tag("project")
                        Text("Local").tag("local")
                    }
                }
                Button("Install…") {
                    pending = Change(action: .install, selector: selector.trimmingCharacters(in: .whitespacesAndNewlines),
                                     scope: provider == .claude ? scope : nil)
                }.disabled(running || loading || selector.isEmpty)
            }
        } header: {
            Text("Plugins")
        } footer: {
            Text("Start a new session after changing plugins.")
        }
        .alert(item: $pending) { change in
            let scope = change.scope.map { " (\($0))" } ?? ""
            let confirm: () -> Void = { Task { await apply(change) } }
            let title = Text(change.action.rawValue)
            return Alert(title: Text("\(change.action.rawValue) \(change.selector)\(scope)?"),
                         message: Text("Plugins can run commands as your user. Only use sources you trust."),
                         primaryButton: change.action == .remove ? .destructive(title, action: confirm) : .default(title, action: confirm),
                         secondaryButton: .cancel())
        }
        .task(id: revision) {
            loading = true
            sources = await ExtensionSource.load(provider: provider, directory: directory)
            do {
                let data = try await AgentCLI.run(provider, ["plugin", "list", "--json"], directory: directory, timeout: 45)
                plugins = try InstalledPlugin.list(data, provider: provider)
                problem = nil
            } catch {
                plugins = []
                problem = "Couldn't list plugins: \(error.localizedDescription)"
            }
            loading = false
        }
        ForEach(ExtensionSource.Kind.allCases, id: \.self) { kind in
            let files = sources.filter { $0.kind == kind }
            Section(kind.rawValue) {
                if files.isEmpty && !loading { Text("No local sources found").foregroundStyle(.secondary) }
                ForEach(files.indices, id: \.self) { index in
                    let file = files[index]
                    DisclosureGroup {
                        Text(file.url.path).font(.caption).textSelection(.enabled)
                        if let error = file.error {
                            Text("Couldn't read source: \(error)").foregroundStyle(.orange)
                        }
                        ForEach(file.names, id: \.self) { Text($0).textSelection(.enabled) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    } label: {
                        Text("\(file.scope) · \(file.url.lastPathComponent) (\(file.names.count))")
                    }
                }
            }
        }
    }

    private func inspect(_ title: String, _ arguments: [String]) -> some View {
        Button(title) {
            do {
                try AgentTerminal.open(provider, arguments, directory: directory)
            } catch {
                problem = "Couldn't open Terminal: \(error.localizedDescription)"
            }
        }
    }

    private func action(_ action: InstalledPlugin.Action, _ plugin: InstalledPlugin) -> some View {
        Button(action.rawValue) {
            pending = Change(action: action, selector: plugin.selector, scope: plugin.scope)
        }
    }

    private func apply(_ change: Change) async {
        running = true
        defer { running = false }
        do {
            let arguments = try change.action.arguments(provider: provider, selector: change.selector, scope: change.scope)
            _ = try await AgentCLI.run(provider, arguments, directory: directory, timeout: 90)
            if change.action == .install { selector = "" }
            revision += 1
        } catch {
            problem = "Couldn't \(change.action.rawValue.lowercased()) plugin: \(error.localizedDescription)"
        }
    }
}
