import FlockKit
import SwiftUI

struct PluginSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    @Binding var revision: Int
    @State private var plugins: [InstalledPlugin]?
    @State private var busy = false
    @State private var problem: String?
    @State private var installing = false
    @State private var pending: Change?

    struct Change: Identifiable {
        let action: InstalledPlugin.Action
        let selector: String
        let scope: String?
        var id: String { selector }
    }

    var body: some View {
        Form {
            Section {
                if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
                if let plugins {
                    if plugins.isEmpty, problem == nil { Text("No plugins installed").foregroundStyle(.secondary) }
                    ForEach(plugins.indices, id: \.self) { row(plugins[$0]) }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            } footer: {
                HStack {
                    Text(provider == .claude ? "Changes apply to new and reloaded sessions." : "Changes apply to new sessions.")
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    if writable {
                        Menu("Show in Terminal") {
                            inspect("Installed Plugins", ["plugin", "list"])
                            if provider != .antigravity {
                                inspect("Marketplaces", ["plugin", "marketplace", "list"])
                            } else {
                                inspect("Available Agents", ["agent"])
                            }
                        }
                        .fixedSize()
                        Button("Install Plugin…") { installing = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task(id: revision) { await load() }
        .sheet(isPresented: $installing) {
            PluginInstallation(provider: provider) { change in Task { await apply(change) } }
        }
        .alert(item: $pending) { change in
            let confirm: () -> Void = { Task { await apply(change) } }
            let title = Text(change.action.rawValue)
            return Alert(title: Text("\(change.action.rawValue) \(change.selector)?"),
                         message: Text("Plugins can run commands as your user. Only use sources you trust."),
                         primaryButton: change.action == .remove ? .destructive(title, action: confirm) : .default(title, action: confirm),
                         secondaryButton: .cancel())
        }
    }

    private func row(_ plugin: InstalledPlugin) -> some View {
        let manageable = writable && plugin.scope != "managed"
        let builtIn = plugin.marketplace == "builtin"
        return LabeledContent {
            if provider != .codex, let enabled = plugin.enabled {
                Toggle("Enabled", isOn: Binding(get: { enabled }, set: { request($0 ? .enable : .disable, plugin) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(!manageable)
            }
            if manageable, !builtIn {
                RowMenu {
                    if provider == .claude { Button("Update…") { request(.update, plugin) } }
                    Button("Uninstall…", role: .destructive) { request(.remove, plugin) }
                }
            }
        } label: {
            Text(plugin.name).textSelection(.enabled)
            Text([builtIn ? "Built in" : plugin.marketplace, plugin.version, scope(plugin.scope)].compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func scope(_ scope: String?) -> String? {
        switch scope {
        case "project", "local": "This project only"
        case "managed": "Set by your organization"
        default: nil
        }
    }

    /// Everything that lets a plugin run code asks first.
    private func request(_ action: InstalledPlugin.Action, _ plugin: InstalledPlugin) {
        let change = Change(action: action, selector: plugin.selector, scope: plugin.scope)
        if action == .disable { Task { await apply(change) } } else { pending = change }
    }

    private func inspect(_ title: String, _ arguments: [String]) -> some View {
        Button(title) {
            do {
                try AgentTerminal.open(provider, arguments, directory: directory)
            } catch { problem = "Couldn’t open Terminal: \(error.localizedDescription)" }
        }
    }

    private func load() async {
        do {
            let data = try await AgentCLI.run(provider, ["plugin", "list", "--json"], directory: directory, timeout: 45)
            plugins = try InstalledPlugin.list(data, provider: provider)
            problem = nil
        } catch {
            guard !Task.isCancelled else { return }
            plugins = []
            problem = "Couldn’t list plugins: \(error.localizedDescription)"
        }
    }

    private func apply(_ change: Change) async {
        busy = true
        defer { busy = false }
        do {
            let arguments = try change.action.arguments(provider: provider, selector: change.selector, scope: change.scope)
            _ = try await AgentCLI.run(provider, arguments, directory: directory, timeout: 90)
            revision += 1
        } catch {
            problem = "Couldn’t \(change.action.rawValue.lowercased()) plugin: \(error.localizedDescription)"
        }
    }
}

private struct PluginInstallation: View {
    let provider: Provider
    let install: (PluginSettings.Change) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selector = ""
    @State private var scope = "user"

    var body: some View {
        Form {
            Section {
                TextField("Plugin", text: $selector, prompt: Text("name@marketplace"))
                if provider == .claude {
                    Picker("Available in", selection: $scope) {
                        Text("All projects").tag("user")
                        Text("This project, shared").tag("project")
                        Text("This project, only for you").tag("local")
                    }
                }
            } header: {
                Text("Install Plugin")
            } footer: {
                Text("Plugins can run commands as your user. Only use sources you trust.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Install") {
                    install(.init(action: .install, selector: selector.trimmingCharacters(in: .whitespacesAndNewlines),
                                  scope: provider == .claude ? scope : nil))
                    dismiss()
                }
                .disabled(selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
