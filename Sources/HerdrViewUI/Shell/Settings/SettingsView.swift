import ShellKit
import SwiftUI

/// Content of the Settings window.
public struct SettingsView: View {
    public static let windowID = "settings"

    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.settingsTab) private var tab = SettingsTab.general

    @State private var query = ""
    @State private var result: SettingsTab?
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    @FocusState private var searchFocused: Bool
    private let agentSearchTerms: String
    private let sessionSettings: AnyView?

    private let agentSettings: AnyView?

    private let integrationSettings: AnyView?

    public init(
        sessionSettings: AnyView? = nil, agentSettings: AnyView? = nil, integrationSettings: AnyView? = nil,
        agentSearchTerms: String = ""
    ) {
        self.agentSearchTerms = agentSearchTerms
        self.integrationSettings = integrationSettings
        self.agentSettings = agentSettings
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
    }

    private func flockSettings(_ shortcuts: FlockShortcuts) -> some View {
        let search = SettingsSearch(query)
        let actions: [String] = !search.filtersShortcuts ? [] : services.shortcutEditor(prefixEnabled: prefixEnabled).groups.flatMap { group in
            group.rows.map { group.id + " " + $0.title }
        }
        let pages = search.results(shortcuts: actions, agents: agentSearchTerms)
        let saved = tab == .chatKeys ? SettingsTab.shortcuts : tab
        let current = search.terms.isEmpty ? saved : result ?? saved
        let selected = pages.first { $0.id == current } ?? pages.first
        let selection = Binding<SettingsTab?>(get: { selected?.id }, set: { value in
            guard let value else { return }
            if search.terms.isEmpty { tab = value } else { result = value }
        })
        return NavigationSplitView {
            List(pages, selection: selection) { page in
                Label(page.title, systemImage: page.symbol)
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
        .onChange(of: tab) { query = "" }
    }

    @ViewBuilder private func detail(_ id: SettingsTab, shortcuts: FlockShortcuts) -> some View {
        switch id {
        case .general: GeneralSettings(sessionSettings: sessionSettings)
        case .appearance: AppearanceSettings()
        case .statusline: StatuslineSettings()
        case .shortcuts, .chatKeys: FlockShortcutsSettings(shortcuts: shortcuts)
        case .notifications: NotificationSettings()
        case .agents: agentSettings
        case .integrations: integrationSettings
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
    @AppStorage(PreferenceKey.cycleIncludesTerminals) private var cycleIncludesTerminals = false
    @AppStorage(PreferenceKey.compactTerminalRows) private var compactTerminalRows = false
    @AppStorage(PreferenceKey.confirmArchive) private var confirmArchive = true
    @AppStorage(PreferenceKey.readDelay) private var readDelay = Int(SeenDwell.defaultDwell)
    @AppStorage(PreferenceKey.collapsedSidebar) private var collapsedSidebar = CollapsedSidebar.dock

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
                    Stepper("Mark as read after \(readDelay) \(readDelay == 1 ? "second" : "seconds")", value: $readDelay, in: 1...60)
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
            Section {
                if nativeSessions {
                    Toggle("Include terminals when cycling agents", isOn: $cycleIncludesTerminals)
                }
                Toggle("Compact terminal rows", isOn: $compactTerminalRows)
                Picker("Collapsed sidebar", selection: $collapsedSidebar) {
                    Text("Dock").tag(CollapsedSidebar.dock)
                    Text("Hidden").tag(CollapsedSidebar.hidden)
                }
            } header: {
                Text("Sidebar")
            } footer: {
                Text("Each split shows a strip with the status of every pane. Resting the pointer on the strip, or showing another pane in that split, briefly opens a dock with the panes over the split.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .settingsGroup(.sidebar)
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
