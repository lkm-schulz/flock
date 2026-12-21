import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit
import KeymapKit

/// `AgentIntegration` for Claude Code: sessions from the Herdr pane state and the session-start hook, requests from the
/// hook bridge, keybindings from `~/.claude/keybindings.json`.
///
/// Contract, beyond `AgentIntegration`:
/// - One hook bridge subscription serves `pendingRequests()` and every session; it runs while any stream consumes it.
/// - `setup()` reads the hook installation from the Claude Code user settings on every call.
public struct ClaudeIntegration: AgentIntegration {
    /// What every session of the integration shares.
    struct Services: Sendable {
        var models: ClaudeSessionModels
        var requests: HookRequestHub
        var hooks: any HookBridge
        var controller: any AgentController
        var input: any PaneInput
        var screens: any PaneScreenReader
        var slashCommands: any SlashCommandCatalog
        var subagents: any SubagentActivitySource
        /// Herdr status of the agent in a pane, for `ApprovalCheck`.
        var agentStatus: @Sendable (PaneID) async -> AgentStatus
    }

    public let kind: AgentKind = .claude
    public let displayName = "Claude Code"
    public let keymaps: (any AgentKeymapSource)?
    public let chatKeySettings: (any ChatKeySettings)?
    /// Claude Code exits on Ctrl+C or Ctrl+D pressed twice within 800 ms with an empty prompt.
    public let terminalExitKeys: TerminalExitKeys? = TerminalExitKeys(interruptPresses: 2, exitPresses: 2)
    private let services: Services
    private let sessionStarts: any SessionStartSource
    /// AttachedBackgroundSession (removable heuristic): nil follows no attached background session.
    private let attachedBackgroundSessions: AttachedBackgroundSessionFollower?
    private let installation: @Sendable () throws -> HookInstallation

    /// - Parameters:
    ///   - agentStatus: the Herdr status of the agent in a pane (`ApprovalCheck`); `sources.agentWorking` the same for
    ///     a session.
    ///   - installation: reads the hook installation; defaults to the Claude Code user settings.
    public init(
        sources: ClaudeSessionSources, hooks: any HookBridge, controller: any AgentController, input: any PaneInput,
        screens: any PaneScreenReader, slashCommands: any SlashCommandCatalog, subagents: any SubagentActivitySource,
        sessionStarts: any SessionStartSource, keymaps: (any ClaudeKeymapSource)?,
        chatKeySettings: ClaudeChatKeySettings? = nil,
        attachedBackgroundSessions: AttachedBackgroundSessionFollower? = nil,
        agentStatus: @escaping @Sendable (PaneID) async -> AgentStatus,
        installation: @escaping @Sendable () throws -> HookInstallation = { try HookInstallation.read() }
    ) {
        services = Services(
            models: ClaudeSessionModels(sources: sources), requests: HookRequestHub(hooks: hooks), hooks: hooks,
            controller: controller, input: input, screens: screens, slashCommands: slashCommands, subagents: subagents,
            agentStatus: agentStatus
        )
        self.sessionStarts = sessionStarts
        self.attachedBackgroundSessions = attachedBackgroundSessions
        self.keymaps = keymaps.map(ClaudeAgentKeymapSource.init)
        self.chatKeySettings = chatKeySettings
        self.installation = installation
    }

    public func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession {
        ClaudeSession(ClaudeSessionID(rawValue: id.value), pane: pane, services: services)
    }

    // AttachedBackgroundSession (removable heuristic): both functions; without them the defaults of the protocol apply.
    /// The session Herdr reports for the pane; nil for a pane of an attach client whose background session is unknown
    /// (`AttachedBackgroundSessionFollower.problem(of:)`), so the chat shows the reason, not the empty conversation of
    /// the attach client.
    public func sessionID(of agent: Agent) -> AgentSessionID? {
        guard agent.kind == kind, attachedBackgroundSessions?.problem(of: agent.id) == nil else { return nil }
        return AgentSessionID(agent)
    }

    public func sessionProblem(of agent: Agent) -> SessionProblem? {
        attachedBackgroundSessions?.problem(of: agent.id).map { SessionProblem($0) }
    }

    /// Herdr records a new Claude Code session without an event; the session-start hook reports it at once.
    @MainActor public func followSessionChanges(store: any HerdrSessionStore) async {
        // AttachedBackgroundSession (removable heuristic): the second task; without it only the session starts remain.
        async let attached: Void = attachedBackgroundSessions?.follow(store: store) ?? ()
        await followSessionStarts(sessionStarts, store: store)
        await attached
    }

    public func setup() async -> IntegrationSetup {
        let components: [IntegrationSetup.Component]
        var problem: String?
        do {
            let read = try installation()
            components = HookInstallation.Component.allCases.map { component in
                let state: IntegrationSetup.Component.State = switch read.states[component] ?? .missing {
                case .missing: .missing
                case let .installed(path): .installed(path: path)
                case let .broken(path, reason): .broken(path: path, reason: reason)
                }
                return IntegrationSetup.Component(
                    id: component.rawValue, title: component.script, detail: component.detail, state: state
                )
            }
        } catch {
            // Without a readable settings file no hook counts as installed.
            components = HookInstallation.Component.allCases.map { component in
                IntegrationSetup.Component(id: component.rawValue, title: component.script, detail: component.detail, state: .missing)
            }
            problem = error.localizedDescription
        }
        return IntegrationSetup(
            components: components,
            summary: "Hooks show permission dialogs and live output of Claude agents. Status comes from ~/.claude/settings.json.",
            problem: problem,
            installer: IntegrationSetup.Installer(
                candidates: Self.installScripts, title: "Install Hooks…", confirmation: "Install Claude Code hooks?",
                completion: "Hooks installed. Restart running Claude Code sessions to load them."
            )
        )
    }

    /// `scripts/install-hooks.sh`: in the app bundle resources, or in the source checkout for development builds.
    static var installScripts: [URL] {
        var urls: [URL] = []
        if let resources = Bundle.main.resourceURL { urls.append(resources.appending(path: "scripts/install-hooks.sh")) }
        // Sources/ClaudeKit/<file> → repository root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        urls.append(root.appending(path: "scripts/install-hooks.sh"))
        return urls
    }

    public func pendingRequests() -> AsyncStream<[AgentRequest]> {
        let hub = services.requests
        return AsyncStream { continuation in
            let task = Task {
                for await requests in hub.stream() { continuation.yield(requests.map(ClaudeRequests.request)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func problems() -> AsyncStream<String?> {
        let hooks = services.hooks
        return AsyncStream { continuation in
            let task = Task {
                for await problem in hooks.problems() { continuation.yield(problem?.localizedDescription) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension HookInstallation.Component {
    var detail: String {
        switch self {
        case .permissions: "Permission dialogs, questions and plans in the chat"
        case .stream: "Live text while Claude Code writes a reply"
        case .events: "Compaction progress and session changes"
        case .statusline: "Statusline values"
        }
    }
}

/// One subscription to `HookBridge.requests()` shared by every consumer (`SharedStream` contract).
typealias HookRequestHub = SharedStream<[HookRequest]>

extension SharedStream where Element == [HookRequest] {
    convenience init(hooks: any HookBridge) {
        self.init(initial: []) { hooks.requests() }
    }
}
