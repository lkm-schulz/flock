import AgentKit
import AppKit
import Foundation
import HerdrKit
import KeymapKit
import Observation
import ShellKit
import StatuslineKit
import TerminalKit
import ThemeKit

/// Every service the UI uses, behind its protocol. Built once by the composition root and injected with
/// `.environment(services)`; views never construct services.
@MainActor @Observable
public final class AppServices {
    /// Set by the command palette; the Settings window shows the target and clears it.
    var settingsTarget: SettingsTarget?
    /// Agent panes of Settings, which Settings search and the command palette find too.
    @ObservationIgnored package var agentSettings: [AgentSettingsPage] = []
    package var cleanPrompt: (@Sendable (String) async throws -> String)?
    package var summarizeNotes: (@Sendable ([String]) async throws -> String)?
    @ObservationIgnored package var selectAgentSettings: ((PaneID, SlashCommand?, SessionStatus) -> SettingsTab?)?
    @ObservationIgnored package var attachmentStorage: AttachmentStorage?
    @ObservationIgnored package var draftPanes: (() -> [PaneID: TerminalID])?
    /// Accounts of the agents and the sign-in window; nil leaves signing in to the agents.
    @ObservationIgnored package var signIn: SignInCenter?
    @ObservationIgnored package var forkSession: ((PaneID, String?) async throws -> PaneID)?
    @ObservationIgnored package var startFreshSession: ((PaneID) async throws -> PaneID)?
    @ObservationIgnored package var flockShortcuts: FlockShortcuts?
    private(set) var shortcutFile = FlockShortcutFile() {
        didSet {
            if oldValue.window != shortcutFile.window { windowBindings = WindowBindings(overrides: shortcutFile.window) }
        }
    }
    private var windowBindings = WindowBindings(overrides: [:])
    private(set) var agentShortcuts: [AgentKind: FlockAgentShortcuts] = [:]
    var windowShortcuts: [String: [String]] { shortcutFile.window }

    package func shellBindings(prefixEnabled: Bool) -> ShellKeyBindings {
        if makeSessionWindow != nil {
            return windowBindings.bindings(prefixEnabled: prefixEnabled)
        }
        return ShellKeyBindings(keymap: keymap ?? .herdrDefaults, prefixEnabled: prefixEnabled)
    }

    @ObservationIgnored package var makeSessionWindow: (() -> any SessionWindow)?
    public let session: any HerdrSessionStore
    public let commands: any ShellSessionCommands
    var herdrCommands: (any HerdrCommands)? { commands as? any HerdrCommands }
    /// Agent integrations; the chat reaches every agent through their sessions.
    public let agents: AgentRegistry
    /// The integrations as the shell needs them: which panes have a chat, how their titles read.
    public let agentSupport: AgentSupport
    public let keymaps: (any KeymapSource)?
    public let terminals: any TerminalFeedFactory
    public let themes: any ThemeStore
    public let statuslines: any StatuslineStore
    /// Chat keymap file; nil keeps `ChatKeymap.defaults` (renders, previews).
    public let chatKeymaps: (any ChatKeymapStore)?
    /// Agent notifications and sounds; nil presents none (renders, previews).
    public let alerts: AgentAlertCenter?
    @ObservationIgnored public let markdown: any MarkdownRenderer
    /// Build channel; dev builds leave the global agent settings alone.
    @ObservationIgnored public let channel: AppChannel
    /// Build at the path the app was launched from; nil disables the update notice (dev builds, bare executable).
    @ObservationIgnored let installedBuilds: (any InstalledBuildSource)?
    /// Build of this process, compared against `installedBuilds`.
    @ObservationIgnored let runningBuild: BuildVersion?
    @ObservationIgnored let windows = WindowDirectory()
    /// Which mirror holds the single Herdr control session of each pane.
    let terminalControl = TerminalControlLeases()
    /// Unsent prompt text and attachments per pane; outlives the chat view, which switching panes recreates, and the
    /// app run, when a draft store is given.
    let drafts: PromptDrafts
    /// Conversation state per agent session; outlives the chat view, so switching panes reads no history again.
    let chatFeeds: ChatFeeds

    /// Status line layout of every chat. A layout file that stops parsing keeps the last layout and reports why under
    /// `errors["Statusline"]`.
    public private(set) var statusline: StatuslineLayout = .default

    /// Chat key bindings of every agent chat (scrolling, interrupt, exit). A file that stops parsing keeps the last
    /// keymap and reports why under `errors["Chat Keys"]`; entries that do not resolve are in `ChatKeymap.issues`.
    public private(set) var chatKeymap: ChatKeymap = .defaults

    /// Pending requests of every integration (`AgentIntegration.pendingRequests`), kept current by `run()`.
    public private(set) var pendingRequests: [AgentKind: [AgentRequest]] = [:]
    /// Session activities of every integration (`AgentIntegration.activities`), kept current by `run()`.
    @ObservationIgnored let sessionActivities = SessionActivities()
    /// Theme the windows show: the unsaved Settings edit or font size change while one exists, otherwise `storedTheme`.
    public var theme: ThemeKit.Theme { themePreview ?? resizedTheme ?? storedTheme }
    /// Font size change `storedTheme` does not hold yet, so repeated key presses add up.
    private var resizedTheme: ThemeKit.Theme?
    /// Theme as last read from `themes`.
    public private(set) var storedTheme: ThemeKit.Theme
    /// Settings › Appearance edit not saved yet, so windows follow every change at once.
    var themePreview: ThemeKit.Theme?
    /// Active Herdr key bindings; nil until the keymap source delivered one.
    public private(set) var keymap: Keymap?
    /// Every keymap issue, shown in Settings; only a config that was not applied also shows as a window banner.
    public private(set) var keymapProblem: String?
    /// Active agent key bindings of chat splits per integration with a keymap source (`AgentIntegration.keymaps`);
    /// the source defaults until the source delivered a keymap. Read through `agentKeymap(for:)`.
    public private(set) var agentKeymaps: [AgentKind: AgentKeymap] = [:]
    /// Every agent keymap issue per integration, shown in Settings; only a file that was not applied also shows as a
    /// banner.
    public private(set) var agentKeymapProblems: [AgentKind: String] = [:]
    /// Service failures to show the user, keyed by service name.
    public private(set) var errors: [String: String] = [:]
    /// Newer build installed over the running one; a relaunch runs it.
    public private(set) var installedUpdate: BuildVersion?
    /// Messages the user dismissed, keyed by service name; the same message stays hidden, a new one shows again.
    private var dismissed: [String: String] = [:]

    /// `errors` the user has not dismissed, sorted by service name.
    public var visibleErrors: [(service: String, message: String)] {
        errors.filter { dismissed[$0.key] != $0.value }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// Hides the current error of `service` until its message changes.
    public func dismissError(of service: String) {
        dismissed[service] = errors[service]
    }

    public init(
        session: any HerdrSessionStore, commands: any ShellSessionCommands, agents: AgentRegistry, keymaps: (any KeymapSource)? = nil,
        terminals: any TerminalFeedFactory, themes: any ThemeStore, statuslines: any StatuslineStore,
        chatKeymaps: (any ChatKeymapStore)? = nil, markdown: any MarkdownRenderer, channel: AppChannel, alerts: AgentAlertCenter? = nil, installedBuilds: (any InstalledBuildSource)? = nil,
        runningBuild: BuildVersion? = nil, drafts draftStore: (any DraftStore)? = nil, startupError: String? = nil
    ) {
        self.session = session
        self.commands = commands
        self.agents = agents
        agentSupport = AgentSupport(chatKinds: Set(agents.kinds.map(\.rawValue))) { title, kind in
            agents.integration(for: AgentKind(rawValue: kind))?.displayTitle(title) ?? title
        }
        self.keymaps = keymaps
        self.terminals = terminals
        self.themes = themes
        self.storedTheme = themes.defaultTheme
        self.statuslines = statuslines
        self.chatKeymaps = chatKeymaps
        self.markdown = markdown
        self.channel = channel
        self.alerts = alerts
        self.installedBuilds = installedBuilds
        self.runningBuild = runningBuild
        drafts = PromptDrafts(store: draftStore)
        chatFeeds = ChatFeeds()
        if let startupError { errors["Herdr"] = startupError }
        drafts.report = { [weak self] in self?.report($0, from: "Drafts") }
        drafts.load()
    }

    @ObservationIgnored private var runTask: Task<Void, Never>?

    /// Starts the session store, agent integrations, theme and keymap for the app lifetime. Idempotent, so every window may
    /// call it; the services run once however many windows exist.
    public func start() {
        guard runTask == nil else { return }
        runTask = Task { await run() }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.drafts.flush() } }
    }

    private func run() async {
        async let session: Void = session.run()
        async let integrations: Void = runIntegrations()
        async let theme: Void = runTheme()
        async let keymap: Void = runKeymap()
        async let agentKeymaps: Void = runAgentKeymaps()
        async let statusline: Void = runStatusline()
        async let chatKeymap: Void = runChatKeymap()
        async let updates: Void = runInstalledBuilds()
        async let alerts: Void = alerts?.run(services: self) ?? ()
        async let storage: Void = attachmentStorage?.run() ?? ()
        async let draftPanes: Void = followSessionForDrafts()
        async let accounts: Void = followAccounts()
        _ = await (session, integrations, theme, keymap, agentKeymaps, statusline, chatKeymap, updates, alerts, storage, draftPanes, accounts)
    }

    private func followAccounts() async {
        await signIn?.run { [drafts] pane, prompt in drafts.putBack(prompt.text, prompt.files, in: pane) }
    }

    /// Follows session changes, pending requests and problems of every integration. Problems show under the
    /// integration display name.
    private func runIntegrations() async {
        await withDiscardingTaskGroup { group in
            for kind in agents.kinds {
                guard let integration = agents.integration(for: kind) else { continue }
                group.addTask { await self.follow(integration) }
            }
        }
    }

    /// Runs the setup actions an integration marks `runsAtLaunch`; a failure shows under `<display name> Setup`. Dev
    /// builds skip them: the actions edit agent config every session of the agent reads, which dev builds leave alone
    /// like the Claude Code hook installer.
    private func runLaunchSetup(of integration: any AgentIntegration) async {
        guard channel == .release else { return }
        for action in await integration.setup().actions where action.runsAtLaunch {
            do {
                _ = try await action.perform()
                setError("\(integration.displayName) Setup", nil)
            } catch {
                setError("\(integration.displayName) Setup", "\(action.title) failed: \(error.localizedDescription)")
            }
        }
    }

    private func follow(_ integration: any AgentIntegration) async {
        async let setup: Void = runLaunchSetup(of: integration)
        async let sessions: Void = integration.followSessionChanges(store: session)
        async let requests: Void = followRequests(of: integration)
        async let activities: Void = followActivities(of: integration)
        async let problems: Void = followProblems(of: integration)
        _ = await (setup, sessions, requests, activities, problems)
    }

    private func followActivities(of integration: any AgentIntegration) async {
        for await activities in integration.activities() {
            sessionActivities.update(activities, of: integration.kind)
        }
    }

    private func followRequests(of integration: any AgentIntegration) async {
        for await requests in integration.pendingRequests() where pendingRequests[integration.kind] != requests {
            pendingRequests[integration.kind] = requests
        }
    }

    private func followProblems(of integration: any AgentIntegration) async {
        for await problem in integration.problems() { setError(integration.displayName, problem) }
    }

    /// Session of the agent in `pane`, from the integration of its kind; nil for panes without agent, of a kind no
    /// integration handles, or without known session.
    public func agentSession(for pane: PaneID) -> (any AgentSession)? {
        session.snapshot.agent(in: pane).flatMap(agents.session(for:))
    }

    /// Why the chat of `pane` shows no conversation (`AgentIntegration.sessionProblem`); nil when nothing stands in the way.
    public func sessionProblem(for pane: PaneID) -> SessionProblem? {
        guard let agent = session.snapshot.agent(in: pane) else { return nil }
        return agents.integration(for: agent.kind)?.sessionProblem(of: agent)
    }

    /// Integration of the agent in `pane`.
    public func integration(for pane: PaneID) -> (any AgentIntegration)? {
        agents.integration(for: session.snapshot.agent(in: pane)?.kind)
    }

    /// Feeds the panes of every snapshot loaded from Herdr to `drafts`; the empty snapshot before the first load and
    /// the stale one kept while disconnected are not passed on.
    private func followSessionForDrafts() async {
        let states = Observations { [session, draftPanes] () -> [PaneID: TerminalID]? in
            guard session.connection == .live else { return nil }
            if let draftPanes { return draftPanes() }
            return Dictionary(session.snapshot.panes.map { ($0.id, $0.terminalID) }, uniquingKeysWith: { first, _ in first })
        }
        for await panes in states {
            if let panes { drafts.sessionChanged(panes: panes) }
        }
    }

    /// Sidebar state of `pane` with its agent `agent` (`PaneActivity`): pending requests of the integration, the activity
    /// the integration reports for the session, Herdr status. Observes the activity of that session only.
    public func activity(of pane: Pane, agent: Agent?) -> PaneActivity {
        if self.session.pausedPanes.contains(pane.id) { return .paused }
        let session = agent.flatMap(agents.sessionID(of:))
        return PaneActivity(
            pane: pane, agent: agent, hasPendingRequest: requests(for: session).contains(where: \.blocksTurn),
            reported: sessionActivities.activity(of: session).map(PaneActivity.Reported.init)
        )
    }

    /// Pending requests of `session` from `pendingRequests`.
    public func requests(for session: AgentSessionID?) -> [AgentRequest] {
        guard let session else { return [] }
        return pendingRequests[session.kind, default: []].filter { $0.session == session }
    }

    /// Answers `request` of `session`; nil, with the reason in `errors`, when the answer could not be delivered.
    public func respond(
        to request: AgentRequest, of session: any AgentSession, with response: RequestResponse
    ) async -> RequestOutcome? {
        do {
            let outcome = try await session.respond(to: request.id, with: response)
            setError("Permission reply", nil)
            return outcome
        } catch {
            setError("Permission reply", error.localizedDescription)
            return nil
        }
    }

    public func report(_ error: (any Error)?, from service: String) {
        setError(service, error?.localizedDescription)
    }

    /// Writes only changes, so repeated stream elements do not invalidate every view reading `errors`.
    private func setError(_ service: String, _ message: String?) {
        if errors[service] != message { errors[service] = message }
    }

    /// Changes the chat and code font size by `points` and saves the theme; no effect at the end of the size range.
    func resizeFonts(by points: Double) {
        if let next = theme.resizingFonts(by: points) { saveFontSizes(of: next) }
    }

    /// Theme with the default font sizes; equals `theme` while those are in use.
    var themeWithDefaultFontSizes: ThemeKit.Theme { theme.withFontSizes(of: themes.defaultTheme) }

    func resetFontSizes() { saveFontSizes(of: themeWithDefaultFontSizes) }

    private func saveFontSizes(of next: ThemeKit.Theme) {
        guard next != theme else { return }
        let saving = resizedTheme != nil
        resizedTheme = next
        guard !saving else { return }
        Task {
            var saved: ThemeKit.Theme?
            while let next = resizedTheme, next != saved {
                do {
                    try await themes.save(next)
                    saved = next
                } catch {
                    resizedTheme = nil
                    setError("Theme", "Couldn’t save font size: \(error.localizedDescription)")
                }
            }
            // Saving the stored theme again yields no stream element that would end the change.
            if resizedTheme == storedTheme { resizedTheme = nil }
        }
    }

    private func runTheme() async {
        for await state in themes.states() {
            if state.theme != storedTheme { storedTheme = state.theme }
            if resizedTheme == storedTheme { resizedTheme = nil }
            setError("Theme", state.error?.localizedDescription)
        }
    }

    /// Agent keymap of the integration of `kind`; nil when the integration mirrors no agent keymap, so no agent key
    /// reaches its chats.
    public func agentKeymap(for kind: AgentKind?) -> AgentKeymap? {
        guard let kind else { return nil }
        if flockShortcuts != nil { return agentShortcuts[kind]?.keymap }
        guard let source = agents.integration(for: kind)?.keymaps else { return nil }
        return agentKeymaps[kind] ?? source.defaults
    }

    /// Follows the keymap source of every integration that has one (`AgentIntegration.keymaps`).
    private func runAgentKeymaps() async {
        guard flockShortcuts == nil else { return }
        await withTaskGroup(of: Void.self) { group in
            for kind in agents.kinds {
                guard let integration = agents.integration(for: kind), let source = integration.keymaps else { continue }
                let name = integration.displayName
                group.addTask { await self.runAgentKeymap(kind, name: name, source: source) }
            }
        }
    }

    private func runAgentKeymap(_ kind: AgentKind, name: String, source: any AgentKeymapSource) async {
        let errorKey = "\(name) Shortcuts"
        do {
            for try await keymap in source.keymaps() {
                if keymap != agentKeymaps[kind] { agentKeymaps[kind] = keymap }
                let problem = keymap.issues.isEmpty ? nil : keymap.issues.map(\.message).joined(separator: "\n")
                if problem != agentKeymapProblems[kind] { agentKeymapProblems[kind] = problem }
                let file = (keymap.configPath as NSString).lastPathComponent
                setError(errorKey, keymap.error.map { "\(name) \(file) not applied: \($0.message)" })
            }
        } catch {
            agentKeymapProblems[kind] = error.localizedDescription
            setError(errorKey, error.localizedDescription)
        }
    }

    private func runKeymap() async {
        guard let keymaps else { return }
        do {
            for try await keymap in keymaps.keymaps() {
                self.keymap = keymap
                keymapProblem = keymap.diagnostics.isEmpty ? nil : keymap.diagnostics.joined(separator: "\n")
                // Warnings (one entry kept its default) stay in Settings; a config that was not applied gets a banner.
                setError("Shortcuts", keymap.error.map { "Herdr config not applied: \($0.message)" })
            }
        } catch {
            keymapProblem = error.localizedDescription
            setError("Shortcuts", error.localizedDescription)
        }
    }

    private func runStatusline() async {
        for await state in statuslines.states() {
            if state.layout != statusline { statusline = state.layout }
            setError("Statusline", state.error?.localizedDescription)
        }
    }

    private func runChatKeymap() async {
        if let flockShortcuts {
            for await state in flockShortcuts.store.states() {
                if shortcutFile != state.file { shortcutFile = state.file }
                let chat = state.file.chat
                if chatKeymap != chat { chatKeymap = chat }
                for kind in agents.kinds {
                    let shortcuts = flockShortcuts.agent(kind, state.file.agents[kind.rawValue] ?? [:])
                    if agentShortcuts[kind] != shortcuts { agentShortcuts[kind] = shortcuts }
                }
                setError("Shortcut File", state.error)
            }
            return
        }
        guard let chatKeymaps else { return }
        for await state in chatKeymaps.states() {
            if state.keymap != chatKeymap { chatKeymap = state.keymap }
            setError("Chat Keys", state.error)
        }
    }

    /// Replaces the chat bindings of the actions the harness of `kind` binds with its key settings
    /// (`ChatKeySync.imported`) and saves the chat keymap; returns the harness sequences left out.
    func importChatKeys(from kind: AgentKind) async throws -> [ChatKeySync.Skipped] {
        guard let chatKeymaps, let settings = agents.integration(for: kind)?.chatKeySettings else { return [] }
        let harness = try await Task.detached { try settings.read() }.value
        let result = ChatKeySync.imported(harness, into: chatKeymap, actions: settings.actions)
        try await chatKeymaps.save(result.keymap, actions: settings.actions)
        return result.skipped
    }

    /// Saves the bindings of `actions` from `keymap` to the chat keymap file (`ChatKeymapStore.save(_:actions:)`); chats
    /// follow through the reload.
    func saveChatKeys(_ keymap: ChatKeymap, actions: [ChatKeyAction]) async throws {
        try await chatKeymaps?.save(keymap, actions: actions)
    }

    /// Writes the chat bindings to the key settings of the harness of `kind` (`ChatKeySync.exported`); returns whether
    /// the file changed and the chat sequences the harness cannot express.
    func writeChatKeys(to kind: AgentKind) async throws -> (changed: Bool, skipped: [ChatKeySync.Skipped]) {
        guard flockShortcuts == nil, let settings = agents.integration(for: kind)?.chatKeySettings else { return (false, []) }
        let keymap = chatKeymap
        return try await Task.detached {
            let result = ChatKeySync.exported(
                keymap, over: try settings.read(), actions: settings.actions, canExpress: settings.canExpress
            )
            return (try settings.write(result.bindings), result.skipped)
        }.value
    }

    private func runInstalledBuilds() async {
        guard let installedBuilds else { return }
        for await build in installedBuilds.builds() {
            installedUpdate = BuildVersion.isUpdate(installed: build, running: runningBuild) ? build : nil
        }
    }
}
