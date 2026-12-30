import AgentKit
import AppKit
import FlockKit
import HerdrViewUI
import ShellKit
import SwiftUI

extension Provider {
    var symbol: String {
        switch self {
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .claude: "sun.max"
        case .antigravity: "sparkles"
        case .terminal: "terminal"
        }
    }

    var tint: Color {
        switch self {
        case .claude: .orange
        case .codex: .indigo
        case .antigravity: .blue
        case .terminal: .gray
        }
    }

    var settingsTab: SettingsTab? {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        case .terminal: nil
        }
    }
}

/// What the agent settings show, kept while the Settings window is closed.
@MainActor @Observable
final class AgentPreferencesSelection {
    /// The chat a slash command opened the settings from.
    struct Chat {
        let session: String
        let provider: Provider
        let status: SessionStatus
        /// Server named by `/mcp login <server>`.
        let login: String?
    }

    var directory = URL.homeDirectory.path
    var paths: [Provider: [AgentPreferencesPage]] = [:]
    var chat: Chat?

    /// Shows the page answering `command`, nil for the main page. False leaves the command to the agent.
    func select(_ provider: Provider, directory: String, session: String, status: SessionStatus,
                command: SlashCommand?) -> Bool {
        guard let path = command.map({ AgentPreferencesPage.path($0, provider: provider) }) ?? [] else { return false }
        self.directory = directory
        paths[provider] = path
        let login = path == [.mcp] ? command?.arguments.dropFirst("login ".count) : nil
        chat = Chat(session: session, provider: provider, status: status,
                    login: login.flatMap { $0.isEmpty ? nil : String($0) })
        return true
    }
}

extension AgentSettingsPage {
    @MainActor static func all(sessionStore: SessionCatalogStore, signIn: SignInCenter, writable: Bool) -> [Self] {
        Provider.agents.compactMap { provider in
            guard let tab = provider.settingsTab else { return nil }
            let terms = AgentPreferencesPage.allCases.flatMap { [$0.rawValue] + $0.commands }
                + AgentPreferencesPage.mainCommands + ConfigurationField.all(provider).map(\.title)
                + ["agents project session live tools"]
            return Self(
                id: tab, title: provider.name, symbol: provider.symbol, keywords: terms.joined(separator: " "),
                problem: {
                    if signIn.account(provider.kind).status == .signedOut { return "Signed out" }
                    return await FlockIntegration(provider: provider).setup().problem
                },
                content: AnyView(AgentPreferences(provider: provider, sessionStore: sessionStore, writable: writable))
            )
        }
    }
}

struct AgentPreferences: View {
    let provider: Provider
    let sessionStore: SessionCatalogStore
    let writable: Bool
    @State private var revision = 0

    private var selection: AgentPreferencesSelection { sessionStore.agentSettings }
    private var chat: AgentPreferencesSelection.Chat? { selection.chat.flatMap { $0.provider == provider ? $0 : nil } }
    private var directories: [String] {
        let workspaces = sessionStore.catalog.openWorkspaces
        return Set(workspaces.compactMap(\.directory) + workspaces.flatMap(\.sessions).compactMap(\.directory)
                   + [URL.homeDirectory.path, selection.directory]).sorted()
    }

    var body: some View {
        NavigationStack(path: Binding(get: { selection.paths[provider] ?? [] }, set: { selection.paths[provider] = $0 })) {
            Form {
                Section {
                    AgentHeader(provider: provider, revision: revision)
                } footer: {
                    if !writable { Text("Use the installed Flock app to change agent settings.") }
                }
                AgentDefaultsSettings(provider: provider, sessionStore: sessionStore, directories: directories, writable: writable, revision: revision)
                Section {
                    ForEach(AgentPreferencesPage.allCases.filter { $0 != .account }, id: \.self) { page in
                        NavigationLink(value: page) {
                            Label { Text(page.rawValue) } icon: { AgentTile(symbol: page.symbol, color: page.tint) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(provider.name)
            .navigationDestination(for: AgentPreferencesPage.self) { page in
                details(page)
                    .navigationTitle(page.rawValue)
                    .toolbar { toolbar(page) }
            }
        }
        .signInHost()
        // Files may have changed in an editor meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if selection.paths[provider, default: []].isEmpty { revision += 1 }
        }
    }

    @ToolbarContentBuilder private func toolbar(_ page: AgentPreferencesPage) -> some ToolbarContent {
        if page != .account {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Project", selection: Binding(get: { selection.directory }, set: { selection.directory = $0 })) {
                        ForEach(directories, id: \.self) { path in
                            Text(verbatim: abbreviated(URL(filePath: path))).tag(path)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(projectName(selection.directory), systemImage: "folder").labelStyle(.titleAndIcon)
                }
                .help("Project")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }.help("Refresh")
        }
    }

    @ViewBuilder private func details(_ page: AgentPreferencesPage) -> some View {
        let directory = selection.directory
        Group {
            switch page {
            case .account:
                AgentDiagnostics(provider: provider, writable: writable, status: chat?.status, revision: $revision)
            case .mcp:
                MCPSettings(provider: provider, directory: directory, writable: writable, login: chat?.login,
                            sessions: sessions, originatingID: chat?.session, revision: revision)
            case .plugins:
                PluginSettings(provider: provider, directory: directory, writable: writable, revision: $revision)
            case .extensions:
                ExtensionSettings(provider: provider, directory: directory, revision: revision,
                                  session: chat.flatMap { sessionStore.catalog.session($0.session) })
            case .instructions, .files:
                AgentFilesSettings(provider: provider, directory: directory, writable: writable, page: page,
                                   revision: revision)
            }
        }
        .id(directory)
    }

    /// Connected sessions whose live tools the agent can report.
    private var sessions: [Catalog.Session] {
        guard provider == .codex || provider == .claude else { return [] }
        return sessionStore.catalog.openWorkspaces.flatMap(\.sessions).filter {
            $0.native && $0.archived != true && $0.provider == provider.rawValue
                && $0.directory == selection.directory && $0.status != "disconnected"
        }
    }
}

private extension AgentPreferencesPage {
    var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .mcp: "server.rack"
        case .plugins: "puzzlepiece.extension.fill"
        case .extensions: "wand.and.stars"
        case .instructions: "text.book.closed.fill"
        case .files: "doc.text.fill"
        }
    }

    var tint: Color {
        switch self {
        case .account: .blue
        case .mcp: .teal
        case .plugins: .purple
        case .extensions: .pink
        case .instructions: .brown
        case .files: .gray
        }
    }
}

/// Name, account, and version of the agent, or why it can't run.
private struct AgentHeader: View {
    let provider: Provider
    let revision: Int
    @State private var version: AgentVersion?
    @State private var problem: String?
    @State private var id = UUID()
    @Environment(AppServices.self) private var services

    private var account: AgentAccount { services.signIn?.account(provider.kind) ?? AgentAccount() }

    private var detail: String {
        [account.status == .unknown ? nil : account.statusLine, version?.number.map { "Version \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink(value: AgentPreferencesPage.account) {
            HStack(spacing: 12) {
                AgentTile(symbol: provider.symbol, color: provider.tint, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.name).font(.title3.weight(.semibold))
                    let text = problem ?? version?.problem ?? detail
                    Text(text.isEmpty ? " " : text)
                        .font(.callout)
                        .foregroundStyle(problem == nil && !account.isBlocked ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                }
            }
        }
        // An agent without open sessions is only checked while its account shows.
        .onAppear { services.signIn?.watch(provider.kind, as: id) }
        .onDisappear { services.signIn?.unwatch(id) }
        .task(id: revision) {
            async let setup = FlockIntegration(provider: provider).setup()
            async let version = AgentVersion.load(provider)
            problem = await setup.problem
            self.version = await version
        }
    }
}

/// Version as the command line of the agent reports it.
struct AgentVersion: Sendable {
    var number: String?
    var problem: String?

    static func load(_ provider: Provider) async -> Self {
        do {
            let data = try await AgentCLI.run(provider, ["--version"], directory: URL.homeDirectory.path)
            return Self(number: String(decoding: data, as: UTF8.self).firstMatch(of: /\d+(\.\d+)+\S*/).map { String($0.output.0) })
        } catch { return Self(problem: "Couldn’t check version: \(error.localizedDescription)") }
    }
}
