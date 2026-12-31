import ShellKit
import SwiftUI

/// Settings pane of one agent, shown below "Agents" in the sidebar.
public struct AgentSettingsPage: Identifiable {
    public let id: SettingsTab
    let title: String
    let symbol: String
    let keywords: String
    /// Why the agent can't run, nil when it can.
    let problem: @MainActor () async -> String?
    /// Sets the navigation title itself.
    let content: AnyView

    var searchPage: SettingsSearch.Page { .init(id: id, title: title, symbol: symbol, keywords: keywords) }

    public init(
        id: SettingsTab, title: String, symbol: String, keywords: String,
        problem: @escaping @MainActor () async -> String?, content: AnyView
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.keywords = keywords
        self.problem = problem
        self.content = content
    }
}

extension AppServices {
    var additionalSettingsPages: [SettingsSearch.Page] {
        let pages: [SettingsSearch.Page] = attachmentStorage == nil ? [] : [SettingsSearch.storage]
        return pages + agentSettings.map(\.searchPage)
    }
}

/// Content of the Settings window.
public struct SettingsView: View {
    public static let windowID = "settings"

    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.settingsTab) private var tab = SettingsTab.general

    @State private var query = ""
    @State private var result: SettingsTab?
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    @FocusState private var searchFocused: Bool
    /// Query for the page that `tab` switches to; a page change clears the query otherwise.
    @State private var queryOfNextTab = ""
    private let sessionSettings: AnyView?

    /// Why an agent can't run, by pane.
    @State private var agentProblems: [SettingsTab: String] = [:]

    private let integrationSettings: AnyView?

    public init(
        sessionSettings: AnyView? = nil, integrationSettings: AnyView? = nil
    ) {
        self.integrationSettings = integrationSettings
        self.sessionSettings = sessionSettings
    }

    public var body: some View {
        Group {
            if let shortcuts = services.flockShortcuts {
                flockSettings(shortcuts)
            } else {
                TabView(selection: $tab) {
                    Tab("General", systemImage: "gearshape", value: .general) { GeneralSettings() }
                    Tab("Appearance", systemImage: "paintpalette", value: .appearance) { AppearanceSettings() }
                    Tab("Statusline", systemImage: "menubar.rectangle", value: .statusline) { StatuslineSettings() }
                    Tab("Shortcuts", systemImage: "keyboard", value: .shortcuts) { ShortcutsSettings() }
                    Tab("Chat Keys", systemImage: "text.bubble", value: .chatKeys) { ChatKeysSettings() }
                    Tab("Notifications", systemImage: "bell.badge", value: .notifications) { NotificationSettings() }
                    Tab("Integrations", systemImage: "puzzlepiece.extension", value: .integrations) { IntegrationsSettings() }
                }
            }
        }
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        // Must stay outside the NavigationStack of the agent page: a sheet attached there does not open while a subpage is open.
        .signInHost()
        .onChange(of: services.settingsTarget, initial: true) { _, target in
            guard let target else { return }
            services.settingsTarget = nil
            result = nil
            // A section shows as the search result for its title.
            let title = target.group?.title ?? ""
            if tab == target.tab {
                query = title
            } else {
                queryOfNextTab = title
                tab = target.tab
            }
        }
    }

    private func flockSettings(_ shortcuts: FlockShortcuts) -> some View {
        let search = SettingsSearch(query)
        let actions: [String] = !search.filtersShortcuts ? [] : services.shortcutEditor(prefixEnabled: prefixEnabled).groups.flatMap { group in
            group.rows.map { group.id + " " + $0.title }
        }
        let pages = search.results(shortcuts: actions, additionalPages: services.additionalSettingsPages)
        let agentPages = pages.filter { SettingsTab.agents.contains($0.id) }
        let saved = tab == .chatKeys ? SettingsTab.shortcuts : tab
        let current = search.terms.isEmpty ? saved : result ?? saved
        let selected = pages.first { $0.id == current } ?? pages.first
        let selection = Binding<SettingsTab?>(get: { selected?.id }, set: { value in
            guard let value else { return }
            if search.terms.isEmpty { tab = value } else { result = value }
        })
        return NavigationSplitView {
            List(selection: selection) {
                ForEach(pages.filter { !SettingsTab.agents.contains($0.id) }) { Label($0.title, systemImage: $0.symbol) }
                if !agentPages.isEmpty {
                    Section("Agents") {
                        ForEach(agentPages) { page in
                            HStack {
                                Label(page.title, systemImage: page.symbol)
                                if let problem = agentProblems[page.id] {
                                    Spacer()
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .help(problem)
                                        .accessibilityLabel(problem)
                                }
                            }
                        }
                    }
                }
            }
            .task(id: services.signIn?.accounts.mapValues(\.status)) {
                for page in services.agentSettings { agentProblems[page.id] = await page.problem() }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 26)
            .navigationSplitViewColumnWidth(min: 164, ideal: 186, max: 240)
            .toolbar(removing: .sidebarToggle)
            .searchable(text: $query, placement: .sidebar, prompt: "Search")
            .searchFocused($searchFocused)
            .onSubmit(of: .search) {
                if let selected { tab = selected.id; query = "" }
            }
        } detail: {
            if let selected {
                detail(selected.id, shortcuts: shortcuts)
                    .environment(\.settingsSearch, search)
                    .navigationTitle(selected.title)
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        .onKeyPress(keys: ["f"]) { press in
            guard press.modifiers == .command else { return .ignored }
            searchFocused = true
            return .handled
        }
        .onChange(of: query) { result = nil }
        .onChange(of: tab) {
            query = queryOfNextTab
            queryOfNextTab = ""
        }
    }

    @ViewBuilder private func detail(_ id: SettingsTab, shortcuts: FlockShortcuts) -> some View {
        switch id {
        case .general: GeneralSettings(sessionSettings: sessionSettings)
        case .appearance: AppearanceSettings()
        case .statusline: StatuslineSettings()
        case .shortcuts, .chatKeys: FlockShortcutsSettings(shortcuts: shortcuts)
        case .notifications: NotificationSettings()
        case .claude, .codex, .antigravity: services.agentSettings.first { $0.id == id }?.content.id(id)
        case .integrations: integrationSettings
        case .storage:
            if let storage = services.attachmentStorage { StorageSettings(storage: storage) }
        }
    }
}

struct GeneralSettings: View {
    @Environment(AppServices.self) private var services
    var sessionSettings: AnyView?
    private var nativeSessions: Bool { services.makeSessionWindow != nil }

    @AppStorage(PreferenceKey.directoryCommand) private var directoryCommand = ""
    @AppStorage(PreferenceKey.terminalApp) private var terminalApp = ""
    @AppStorage(PreferenceKey.terminal) private var terminal = TerminalChoice.automatic
    @AppStorage(PreferenceKey.customTerminalCommand) private var customCommand = ""
    @AppStorage(PreferenceKey.reuseHerdrClient) private var reuseClient = true
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @AppStorage(PreferenceKey.unfocusedSplitDim) private var unfocusedDim = UnfocusedSplitDim.standard
    @AppStorage(PreferenceKey.revealTarget) private var revealTarget = RevealTarget.focusedSplit
    @AppStorage(PreferenceKey.markSeenInHerdr) private var markSeenInHerdr = true
    @AppStorage(PreferenceKey.confirmArchive) private var confirmArchive = true
    @AppStorage(PreferenceKey.readDelay) private var readDelay = Int(SeenDwell.defaultDwell)

    var body: some View {
        Form {
            if nativeSessions {
                Section {
                    TextField("Terminal app", text: $terminalApp, prompt: Text("Automatic"))
                        .disabled(!directoryCommand.isEmpty)
                    TextField("Custom command", text: $directoryCommand, prompt: Text("open -a Terminal \"$1\""))
                        .font(.body.monospaced())
                } header: {
                    Text("Open in Terminal")
                } footer: {
                    Text("Leave both fields blank to use Ghostty if installed, otherwise Terminal. A custom shell command overrides the app. Use \"$1\" for the session directory.")
                }
                .settingsGroup(.terminal)
            } else {
                Section {
                    Picker("Terminal", selection: $terminal) {
                        Text("Automatic").tag(TerminalChoice.automatic)
                        Text("Ghostty").tag(TerminalChoice.ghostty)
                        Text("Terminal").tag(TerminalChoice.terminal)
                        Text("Custom command").tag(TerminalChoice.custom)
                    }
                    if terminal == .custom {
                        TextField("Command", text: $customCommand, prompt: Text("open -na WezTerm --args start -- {command}"))
                            .font(.body.monospaced())
                    }
                    Toggle("Reuse a running Herdr client", isOn: $reuseClient)
                } header: {
                    Text("Open in Terminal")
                } footer: {
                    Text(footer).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle(nativeSessions ? "Prefix key sequences" : "Herdr prefix key sequences", isOn: $prefixEnabled)
                Slider(value: $unfocusedDim, in: 0...UnfocusedSplitDim.maximum) {
                    Text("Dim unfocused splits")
                } minimumValueLabel: {
                    Text("Off")
                } maximumValueLabel: {
                    Text("Strong")
                }
                Picker("Pane shown in another split", selection: $revealTarget) {
                    Text("Show in focused split").tag(RevealTarget.focusedSplit)
                    Text("Switch to that split").tag(RevealTarget.splitShowingPane)
                }
            } header: {
                Text("Windows")
            } footer: {
                Text("Applies when you pick a pane in the sidebar or switch panes. A pane shown in two splits takes input in the focused one; the other shows it read-only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.windows)
            Section {
                if nativeSessions {
                    Toggle("Confirm before archiving sessions", isOn: $confirmArchive)
                }
                Toggle("Mark finished agents as seen", isOn: $markSeenInHerdr)
                if nativeSessions {
                    LabeledContent("Mark as read after") {
                        NumberField(
                            title: "Mark as read after", value: Binding { Double(readDelay) } set: { readDelay = Int($0) },
                            range: 1...60, unit: readDelay == 1 ? "second" : "seconds"
                        )
                    }
                    .disabled(!markSeenInHerdr)
                }
            } header: {
                Text(nativeSessions ? "Sessions" : "Herdr")
            } footer: {
                Text(nativeSessions
                    ? "Focusing a session starts the timer. Typing or clicking again marks the session as read immediately."
                    : "After 5 seconds on screen, or once you type or click in its pane. Herdr builds without pane.mark_seen focus the pane instead, and the Herdr terminal UI follows.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.sessions)
            sessionSettings
            UsagePaceSettings().settingsGroup(.usage)
        }
        .formStyle(.grouped)
    }

    private var footer: String {
        switch terminal {
        case .automatic: "Uses Ghostty when installed, else Terminal."
        case .custom: "{command} is replaced by the Herdr command line, quoted for the shell."
        case .ghostty, .terminal: "Starts a new Herdr client when no running client is reused."
        }
    }
}
