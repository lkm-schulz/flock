import FlockKit
import SwiftUI

struct MCPSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    /// Server to sign in to, from `/mcp login <server>`.
    let login: String?
    /// Connected sessions in `directory`.
    let sessions: [Catalog.Session]
    let originatingID: String?
    /// A change checks the servers. Opening the page reads only the files of Claude Code: a check starts its servers.
    let revision: Int

    @State private var servers: [MCPServer]?
    @State private var checked: Int?
    @State private var problem: String?
    @State private var busy = false
    @State private var adding = false
    @State private var removal: MCPServer?

    var body: some View {
        Form {
            if let problem {
                Section { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            }
            if let login, let servers, provider == .codex, !servers.contains(where: { $0.name == login && $0.isRemote }) {
                Section { Text("No remote server named \(login)").foregroundStyle(.orange) }
            }
            if let servers {
                if provider == .claude {
                    section("All Projects", servers.filter { $0.scope == "user" })
                    section(projectName(directory), servers.filter { ["local", "project"].contains($0.scope) })
                    section("Plugins & Other Sources", servers.filter { $0.scope == nil })
                } else {
                    section(nil, servers)
                }
            }
            Section {
                if servers?.isEmpty == true { Text("No servers configured").foregroundStyle(.secondary) }
                if servers == nil, problem == nil { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    if provider == .claude { Text("Refresh connects to every server, which can start local commands.") }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    if writable { Button("Add Server…") { adding = true }.disabled(servers == nil) }
                }
            }
            if provider != .antigravity { SessionInventory(sessions: sessions, originatingID: originatingID) }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task(id: revision) {
            // The first run shows the page; later runs follow the Refresh button.
            let check = checked != nil && checked != revision
            checked = revision
            await perform { servers = try await list(check: check) }
        }
        .sheet(isPresented: $adding) {
            MCPServerForm(provider: provider) { addition in
                // Both commands can replace an existing entry, so the names are read again.
                await change { try addition.command(provider, existing: await list(check: false)) }
            }
        }
        .confirmationDialog("Remove \(removal?.name ?? "")?",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { server in
            Button("Remove", role: .destructive) {
                Task { problem = await change { try server.removeArguments(provider) } }
            }
        }
    }

    @ViewBuilder private func section(_ title: String?, _ servers: [MCPServer]) -> some View {
        if !servers.isEmpty {
            Section {
                ForEach(servers) { row($0) }
            } header: {
                if let title { Text(title) }
            }
        }
    }

    private func row(_ server: MCPServer) -> some View {
        LabeledContent {
            if writable, server.canManage, server.isRemote, server.needsSignIn || server.name == login {
                Button("Sign In…") { authenticate(server, action: "login") }
            } else {
                HStack(spacing: 6) {
                    if let color = server.statusColor {
                        Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(server.status)
                }
            }
            RowMenu { actions(server) }
        } label: {
            Text(server.name).lineLimit(1).truncationMode(.middle).help(server.name)
            Text(detail(server)).help(server.environment.joined(separator: ", "))
        }
    }

    private func detail(_ server: MCPServer) -> String {
        let variables = server.environment.count
        return [
            server.transport == "stdio" ? "Local process" : nil, server.endpoint,
            server.scope == "project" ? "Shared in .mcp.json" : nil,
            variables == 0 ? nil : variables == 1 ? "1 environment variable" : "\(variables) environment variables",
        ].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func actions(_ server: MCPServer) -> some View {
        if writable, server.canManage {
            if provider == .antigravity, ["Enabled", "Disabled"].contains(server.status) {
                let enable = server.status == "Disabled"
                Button(enable ? "Enable" : "Disable") {
                    Task { problem = await change { ["mcp", enable ? "enable" : "disable", server.name] } }
                }
            } else if provider != .antigravity, server.transport != "stdio" {
                Button("Sign In in Terminal…") { authenticate(server, action: "login") }
                Button("Sign Out in Terminal…") { authenticate(server, action: "logout") }
            }
            if provider == .claude, server.scope == nil {
                Button("Look Up Source") {
                    Task {
                        await perform {
                            let result = try await server.claudeDetails(directory: directory)
                            if let index = servers?.firstIndex(of: server) { servers?[index] = result }
                            if result.scope == nil { problem = "\(server.name) isn’t in a configuration file. Manage it in Claude Code." }
                        }
                    }
                }
            }
            Divider()
        }
        ForEach(configFiles(server), id: \.self) { FileActions(url: $0, editable: writable, problem: $problem) }
        if writable, server.canManage, provider != .claude || server.scope != nil {
            Divider()
            Button("Remove…", role: .destructive) { removal = server }
        }
    }

    private func configFiles(_ server: MCPServer) -> [URL] {
        let project = URL(filePath: directory, directoryHint: .isDirectory)
        let files: [URL] = switch provider {
        case .claude where server.scope == "project": [project.appending(path: ".mcp.json")]
        case .claude where server.scope != nil: [MCPServer.claudeUserFile]
        case .codex:
            [provider.userConfiguration] + Provider.projectDirectories(from: project).map { $0.appending(path: ".codex/config.toml") }
        case .antigravity: [provider.configurationHome.appending(path: "config/mcp_config.json")]
        default: []
        }
        return files.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func authenticate(_ server: MCPServer, action: String) {
        do {
            try AgentTerminal.open(provider, ["mcp", action, server.name], directory: directory)
        } catch { problem = "Couldn’t open Terminal: \(error.localizedDescription)" }
    }

    private func list(check: Bool) async throws -> [MCPServer] {
        guard provider == .claude else { return try await MCPServer.list(provider, directory: directory) }
        let configured = try await MCPServer.claudeConfigured(directory: directory)
        guard check else { return configured }
        return MCPServer.merge(checked: try await MCPServer.list(.claude, directory: directory), configured: configured)
    }

    /// Returns why the change failed.
    private func change(_ arguments: () async throws -> [String]) async -> String? {
        busy = true
        defer { busy = false }
        do {
            _ = try await AgentCLI.run(provider, arguments(), directory: directory, timeout: 60)
            servers = try await list(check: false)
            return nil
        } catch { return error.localizedDescription }
    }

    private func perform(_ work: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        problem = nil
        do { try await work() } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}

private extension MCPServer {
    var isRemote: Bool { transport != "stdio" }

    var statusColor: Color? {
        switch status {
        case "Connected": .green
        case "Failed to connect": .red
        case "Pending approval": .orange
        default: nil
        }
    }
}

private struct MCPServerForm: View {
    let provider: Provider
    /// Returns why the server was not added.
    let add: (MCPAddition) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var addition = MCPAddition()
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $addition.name)
                if provider == .claude {
                    Picker("Available in", selection: $addition.scope) {
                        Text("All projects").tag("user")
                        Text("This project, shared").tag("project")
                        Text("This project, only for you").tag("local")
                    }
                }
                Picker("Type", selection: $addition.http) {
                    Text("Web").tag(true)
                    Text("Local Process").tag(false)
                }
                .pickerStyle(.segmented)
                TextField(addition.http ? "Server URL" : "Executable", text: $addition.target)
                if !addition.http {
                    TextField("Arguments", text: $addition.arguments, prompt: Text("One per line"), axis: .vertical)
                }
                if let problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            } header: {
                Text("Add MCP Server")
            } footer: {
                Text("Only add servers you trust. Keep credentials out of URLs and arguments.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    busy = true
                    Task {
                        problem = await add(addition)
                        busy = false
                        if problem == nil { dismiss() }
                    }
                }
                .disabled(busy || addition.name.isEmpty || addition.target.isEmpty)
            }
        }
    }
}

/// Tools of the servers a running session is connected to.
private struct SessionInventory: View {
    let sessions: [Catalog.Session]
    let originatingID: String?
    @State private var selectedID: String?

    var body: some View {
        let selected = sessions.first { $0.id == (selectedID ?? originatingID) }
        Section("Tools in a Session") {
            if sessions.isEmpty {
                Text("No connected sessions in this project").foregroundStyle(.secondary)
            } else {
                Picker("Session", selection: Binding(get: { selected?.id }, set: { selectedID = $0 })) {
                    Text("None").tag(String?.none)
                    ForEach(sessions) { Text($0.name).tag(String?.some($0.id)) }
                }
            }
        }
        if let selected { SessionMCPSettings(session: selected).id(selected.id) }
    }
}
