import AppKit
import FlockKit
import SwiftUI

struct MCPSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    let login: String?

    var body: some View {
        MCPInventory(provider: provider, directory: directory, writable: writable, login: login)
            .id([provider.rawValue, directory])
    }
}

private struct MCPInventory: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    let login: String?

    @State private var servers: [MCPServer]?
    @State private var error: String?
    @State private var busy = false
    @State private var adding = false
    @State private var addition = MCPAddition()
    @State private var removal: MCPServer?

    var body: some View {
        Section {
            HStack {
                Button(provider == .claude ? "Check servers" : "Refresh") { Task { await reload() } }
                if writable, servers != nil {
                    Button("Add server…") { adding = true }
                }
                if busy { ProgressView().controlSize(.small) }
            }
            if let error {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let servers {
                if servers.isEmpty { Text("No servers configured").foregroundStyle(.secondary) }
                if let login, !login.isEmpty, provider == .codex {
                    if let match = servers.first(where: { $0.name == login && $0.canManage && $0.transport != "stdio" }) {
                        if writable {
                            Button("Sign in to \(login)…") { authenticate(match, action: "login") }
                        }
                    } else {
                        Text("No remote server named \(login)").foregroundStyle(.orange)
                    }
                }
                ForEach(servers) { server in
                    DisclosureGroup {
                        details(server)
                    } label: {
                        LabeledContent(server.name, value: server.status)
                    }
                }
            }
        } footer: {
            Text(provider == .claude
                 ? "Checking servers can start local commands. Results reflect a new Claude Code process."
                 : "Saved configuration may differ from the running session. Refresh after signing in or editing files.")
        }
        .disabled(busy)
        .task {
            if provider != .claude { await reload() }
        }
        .confirmationDialog("Remove \(removal?.name ?? "") from \(removal?.scope ?? "user") configuration?",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { server in
            Button("Remove", role: .destructive) {
                Task { await change { try server.removeArguments(provider) } }
            }
        }
        if adding, let servers {
            Section {
                TextField("Name", text: $addition.name)
                if provider == .claude {
                    Picker("Scope", selection: $addition.scope) {
                        Text("Local (private to this project)").tag("local")
                        Text("Project (shared)").tag("project")
                        Text("User").tag("user")
                    }
                }
                Picker("Transport", selection: $addition.http) {
                    Text("HTTP").tag(true)
                    Text("Local process").tag(false)
                }
                TextField(addition.http ? "Server URL" : "Executable", text: $addition.target)
                if !addition.http {
                    TextField("Arguments (one per line)", text: $addition.arguments, axis: .vertical)
                }
                HStack {
                    Button("Cancel") { adding = false; addition = MCPAddition(); error = nil }
                    Button("Add server") {
                        Task {
                            await change {
                                // Both commands can replace an existing entry. Recheck after the form has been open.
                                let latest = provider == .claude ? servers : try await MCPServer.list(provider, directory: directory)
                                return try addition.command(provider, existing: latest)
                            }
                        }
                    }
                }
            } header: {
                Text("Add MCP Server")
            } footer: {
                Text("Use only trusted servers. Keep credentials out of URLs and arguments. Changes persist in \(provider.name) configuration.")
            }
            .disabled(busy)
        }
    }

    @ViewBuilder
    private func details(_ server: MCPServer) -> some View {
        if let scope = server.scope { LabeledContent("Scope", value: scope.capitalized) }
        if let transport = server.transport { LabeledContent("Transport", value: transport) }
        if let endpoint = server.endpoint {
            LabeledContent(server.transport == "stdio" ? "Executable" : "Host", value: endpoint)
        }
        if !server.environment.isEmpty {
            LabeledContent("Environment variables", value: server.environment.joined(separator: ", "))
        }
        if provider == .claude, server.scope == nil, server.canManage {
            Button("Check scope and transport") {
                Task {
                    await perform {
                        let result = try await server.claudeDetails(directory: directory)
                        if let index = servers?.firstIndex(of: server) { servers?[index] = result }
                        if result.scope == nil { error = "Couldn't determine server scope. Manage this server in Claude Code." }
                    }
                }
            }
        }
        ForEach(configFiles(server), id: \.self) { file in
            LabeledContent {
                ConfigurationFileActions(url: file, editable: writable)
            } label: {
                Text(file.path).font(.caption).textSelection(.enabled)
            }
        }
        if writable {
            if server.canManage {
                if provider == .antigravity, ["Enabled", "Disabled"].contains(server.status) {
                    let enable = server.status == "Disabled"
                    Button(enable ? "Enable" : "Disable") {
                        Task { await change { ["mcp", enable ? "enable" : "disable", server.name] } }
                    }
                } else if provider != .antigravity, server.transport != "stdio" {
                    Button("Sign in via Terminal") { authenticate(server, action: "login") }
                    Button("Sign out via Terminal") { authenticate(server, action: "logout") }
                }
                if provider != .claude || server.scope != nil {
                    Button("Remove…", role: .destructive) { removal = server }
                }
            }
        }
    }

    private func configFiles(_ server: MCPServer) -> [URL] {
        let home = provider.configurationHome
        let project = URL(filePath: directory, directoryHint: .isDirectory)
        let files: [URL] = switch provider {
        case .claude where server.scope == "project": [project.appending(path: ".mcp.json")]
        case .claude where server.scope != nil:
            [ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] == nil
                ? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude.json")
                : home.appending(path: ".claude.json")]
        case .codex:
            [provider.userConfiguration] + Provider.projectDirectories(from: project).map { $0.appending(path: ".codex/config.toml") }
        case .antigravity: [home.appending(path: "config/mcp_config.json")]
        default: []
        }
        return files.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func authenticate(_ server: MCPServer, action: String) {
        do {
            try AgentTerminal.open(provider, ["mcp", action, server.name], directory: directory)
        } catch { self.error = error.localizedDescription }
    }

    private func reload() async {
        await perform { servers = try await MCPServer.list(provider, directory: directory) }
    }

    private func change(_ arguments: () async throws -> [String]) async {
        await perform {
            _ = try await AgentCLI.run(provider, arguments(), directory: directory, timeout: 60)
            adding = false
            addition = MCPAddition()
            servers = nil
            servers = try await MCPServer.list(provider, directory: directory)
        }
    }

    private func perform(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do { try await work() } catch { self.error = error.localizedDescription }
    }
}
