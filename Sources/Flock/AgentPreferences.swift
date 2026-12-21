import AgentKit
import FlockKit
import SwiftUI

@MainActor @Observable
final class AgentPreferencesSelection {
    var provider = Provider.claude
    var directory = URL.homeDirectory.path
    var page: AgentPreferencesPage?
    var chat: (id: String, status: SessionStatus, login: String?)?

    func select(_ provider: Provider, directory: String, session: String, status: SessionStatus,
                command: SlashCommand?) -> Bool {
        let destination = command.flatMap { AgentPreferencesPage.destination($0, provider: provider) }
        guard command == nil || destination != nil else { return false }
        self.provider = provider
        self.directory = directory
        page = destination
        let login = destination == .mcp ? command?.arguments.dropFirst("login ".count) : nil
        chat = (session, status, login.map(String.init))
        return true
    }
}

struct AgentPreferences: View {
    let sessionStore: SessionCatalogStore
    let writable: Bool

    static let searchTerms: String = {
        let pages = AgentPreferencesPage.allCases.flatMap { [$0.rawValue] + $0.commands }
        let fields = Provider.agents.flatMap { provider in
            [provider.name] + [true, false].flatMap { ConfigurationField.fields(provider, permissions: $0).map(\.title) }
        }
        return (pages + fields).joined(separator: " ")
    }()

    private var selection: AgentPreferencesSelection { sessionStore.agentSettings }
    private var provider: Provider { selection.provider }
    private var directory: String { selection.directory }
    private var directories: [String] {
        let workspaces = sessionStore.catalog.openWorkspaces
        return Set(workspaces.compactMap(\.directory) + workspaces.flatMap(\.sessions).compactMap(\.directory)
                   + [URL.homeDirectory.path, directory]).sorted()
    }

    var body: some View {
        Form {
            Section {
                Picker("Agent", selection: Binding(get: { provider }, set: {
                    selection.chat = nil
                    selection.provider = $0
                })) {
                    ForEach(Provider.agents, id: \.self) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Working directory", selection: Binding(get: { directory }, set: {
                    selection.chat = nil
                    selection.directory = $0
                })) {
                    ForEach(directories, id: \.self) { path in
                        Text(verbatim: (path as NSString).abbreviatingWithTildeInPath).tag(path)
                    }
                }
                if !writable {
                    Text("Use the installed Flock app to change agent settings.").foregroundStyle(.secondary)
                }
            }
            if let page = selection.page {
                HStack {
                    Button("Agents", systemImage: "chevron.left") { selection.page = nil }
                    Text(page.rawValue).font(.headline)
                }
                details(page).id([provider.rawValue, directory, page.rawValue, selection.chat?.id ?? ""])
            } else {
                Section {
                    ForEach(AgentPreferencesPage.allCases, id: \.self) { page in
                        Button { selection.page = page } label: {
                            HStack {
                                Text(page.rawValue)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                if let chat = selection.chat {
                    Section("Session When Opened") {
                        ForEach(chat.status.settings) { item in
                            if let value = item.displayValue { LabeledContent(item.label, value: value) }
                        }
                        if let tokens = chat.status.contextTokens { LabeledContent("Context tokens", value: tokens.formatted()) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func details(_ page: AgentPreferencesPage) -> some View {
        switch page {
        case .mcp:
            MCPSettings(provider: provider, directory: directory, writable: writable, login: selection.chat?.login)
            if provider == .codex || provider == .claude {
                SessionInventory(
                    sessions: sessionStore.catalog.openWorkspaces.flatMap(\.sessions).filter {
                        $0.native && $0.archived != true && $0.provider == provider.rawValue &&
                            $0.directory == directory && $0.status != "disconnected"
                    },
                    originatingID: selection.chat?.id
                )
            }
        case .extensions:
            ExtensionSettings(provider: provider, directory: directory, writable: writable)
            if provider == .codex, let chat = selection.chat, let session = sessionStore.catalog.session(chat.id) {
                SessionCommands(session: session, commands: ["/skills", "/hooks"])
            }
        case .account:
            AgentDiagnostics(provider: provider, writable: writable, status: selection.chat?.status)
        case .defaults, .permissions, .instructions, .advanced:
            ConfigurationSettings(provider: provider, directory: directory, writable: writable, page: page)
        }
    }
}

private struct SessionInventory: View {
    let sessions: [Catalog.Session]
    let originatingID: String?
    @State private var selectedID: String?

    var body: some View {
        let selected = sessions.first { $0.id == (selectedID ?? originatingID) }
        Section("Live Tools") {
            if sessions.isEmpty {
                Text("No connected sessions in this directory").foregroundStyle(.secondary)
            } else {
                Picker("Session", selection: Binding(get: { selected?.id ?? "" }, set: { selectedID = $0 })) {
                    Text("Choose a session").tag("")
                    ForEach(sessions) { session in Text(session.name).tag(session.id) }
                }
            }
        }
        if let selected { SessionMCPSettings(session: selected).id(selected.id) }
    }
}

private struct SessionCommands: View {
    let session: Catalog.Session
    let commands: [String]
    @State private var result: String?
    @State private var busy = false

    var body: some View {
        Section("Codex Session") {
            ForEach(commands, id: \.self) { command in
                Button("Run \(command) in \(session.name)") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            _ = try await FlockClient().perform(.submit(session: session.id, prompt: .init(text: command)))
                            result = "View results in \(session.name)"
                        } catch { result = error.localizedDescription }
                    }
                }.disabled(busy || session.archived == true || session.status == "disconnected")
            }
            if let result { Text(result).foregroundStyle(.secondary) }
        }
    }
}
