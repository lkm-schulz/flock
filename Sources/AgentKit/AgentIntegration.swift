import Foundation
import HerdrKit

/// Support for one agent kind: finds the session of a pane and builds the `AgentSession` for it.
/// The composition root registers one integration per kind in an `AgentRegistry`; no other module names a concrete
/// integration.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `sessionID(of:)` is synchronous and does no I/O: the session Herdr reports for the pane, or one from state the
///   integration keeps (a session start reported before Herdr caught up, a Codex daemon thread Herdr never reports);
///   nil when the pane runs no session of this kind yet.
/// - `session(_:pane:)` is cheap and never fails; connecting and reading happen when a stream is consumed. Two calls
///   with the same arguments may return different objects that serve the same session.
/// - `followSessionChanges(store:)` refreshes `store` while a pane changes session before Herdr reports it, so the
///   chat follows `/clear` and `/resume` at once. Runs until the calling task is cancelled; integrations without such
///   a signal return at once.
/// - `setup()` reports what the user must install for the integration to work; never throws, problems are components
///   in state `broken`. Its actions with `runsAtLaunch` run once at app launch.
/// - `displayTitle(_:)` is pure: a terminal title of a pane running this agent as the app shows it (Codex drops the
///   thread id it adds for pane matching); the default returns the title unchanged.
/// - `sessionProblem(of:)` is synchronous and does no I/O: why the chat of `agent` shows no conversation (no session
///   matched, agent server unreachable), with an action that removes the cause when the app can; nil when nothing
///   stands in the way. The default returns nil.
/// - `pendingRequests()` yields every pending request of every session of this kind, for alerts and the sidebar of
///   panes without an open chat, the full list on each change; the default finishes at once (the integration reports
///   requests only through `AgentSession.requests()`).
/// - `activities()` yields the activity of every session of this kind the integration follows from the state of the
///   agent itself (`SessionActivity`), for the sidebar and the split titles of every pane, whether a chat shows it or
///   not; the full map on each change. A session absent from the map reports none, and the pane shows the Herdr status.
///   The default finishes at once.
/// - `problems()` yields a message for the error banner while the integration cannot deliver requests (Claude Code:
///   the hook server stopped), nil once it works again; the default finishes at once.
/// - `keymaps` is the source of the agent key bindings, in agent-neutral terms, when the agent has a keymap the chat
///   mirrors; nil (the default) when it has none. The chat routes agent keys only for a session whose integration
///   provides one, and only actions the session capabilities allow (`AgentKeymap.action(named:capabilities:)`).
///   Scrolling, interrupt and exit are chat actions of the app (`ChatKeymap`), not part of an agent keymap.
/// - `terminalExitKeys` is the exit sequence of the agent terminal; the chat sends it to the pane on the second of two
///   idle Ctrl+C or Ctrl+D presses. Nil (the default): the chat forwards neither key.
/// - `chatKeySettings` is the harness config that binds chat actions, for import and export in Settings; nil (the
///   default) when the harness has no such config.
public protocol AgentIntegration: Sendable {
    var kind: AgentKind { get }
    /// Product name for menus and settings, e.g. `Claude Code`, `Codex`.
    var displayName: String { get }

    func sessionID(of agent: Agent) -> AgentSessionID?
    func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession
    @MainActor func followSessionChanges(store: any HerdrSessionStore) async
    func setup() async -> IntegrationSetup
    func pendingRequests() -> AsyncStream<[AgentRequest]>
    func activities() -> AsyncStream<[AgentSessionID: SessionActivity]>
    func problems() -> AsyncStream<String?>
    var keymaps: (any AgentKeymapSource)? { get }
    var terminalExitKeys: TerminalExitKeys? { get }
    var chatKeySettings: (any ChatKeySettings)? { get }
    func displayTitle(_ title: String) -> String
    func sessionProblem(of agent: Agent) -> SessionProblem?
}

public extension AgentIntegration {
    func sessionID(of agent: Agent) -> AgentSessionID? {
        guard agent.kind == kind else { return nil }
        return AgentSessionID(agent)
    }

    @MainActor func followSessionChanges(store: any HerdrSessionStore) async {}

    func pendingRequests() -> AsyncStream<[AgentRequest]> { AsyncStream { $0.finish() } }

    func activities() -> AsyncStream<[AgentSessionID: SessionActivity]> { AsyncStream { $0.finish() } }

    func problems() -> AsyncStream<String?> { AsyncStream { $0.finish() } }

    var keymaps: (any AgentKeymapSource)? { nil }

    var terminalExitKeys: TerminalExitKeys? { nil }

    var chatKeySettings: (any ChatKeySettings)? { nil }

    func displayTitle(_ title: String) -> String { title }

    func sessionProblem(of agent: Agent) -> SessionProblem? { nil }
}

/// Why the chat of a pane shows no conversation.
public struct SessionProblem: Sendable, Hashable {
    public var message: String
    /// Removes the cause on user request (`runsAtLaunch` unused); nil when the user must act outside the app.
    public var action: IntegrationSetup.Action?

    public init(_ message: String, action: IntegrationSetup.Action? = nil) {
        self.message = message
        self.action = action
    }
}

/// What one integration needs installed, for the Integrations settings.
public struct IntegrationSetup: Sendable, Hashable {
    public struct Component: Identifiable, Sendable, Hashable {
        public enum State: Sendable, Hashable {
            case missing
            /// Installed at `path`.
            case installed(path: String)
            /// Present but unusable; `reason` is shown to the user.
            case broken(path: String?, reason: String)
        }

        public var id: String
        public var title: String
        /// What the component enables, one line.
        public var detail: String
        public var state: State

        public init(id: String, title: String, detail: String, state: State) {
            self.id = id
            self.title = title
            self.detail = detail
            self.state = state
        }
    }

    /// A script that installs the components: run with `--dry-run` it prints the changes without making them.
    public struct Installer: Sendable, Hashable {
        /// Places searched for the script, in order; the first existing one runs.
        public var candidates: [URL]
        /// Button title, e.g. `Install Hooks`.
        public var title: String
        /// Title of the confirmation that shows the dry run, e.g. `Install Claude Code hooks?`.
        public var confirmation: String
        /// Message after a successful run.
        public var completion: String

        public init(candidates: [URL], title: String, confirmation: String, completion: String) {
            self.candidates = candidates
            self.title = title
            self.confirmation = confirmation
            self.completion = completion
        }

        public var script: URL? { candidates.first { FileManager.default.fileExists(atPath: $0.path) } }
    }

    /// A change the app makes in process, e.g. one config entry. Equal by `id`.
    public struct Action: Identifiable, Sendable, Hashable {
        public var id: String
        /// Button title, e.g. `Add Thread ID to Terminal Title`.
        public var title: String
        /// The app performs the action at launch, without asking.
        public var runsAtLaunch: Bool
        /// Makes the change; idempotent. Returns a message for the user when something changed, nil when nothing had to.
        /// Throws with the reason when the change cannot be made.
        public var perform: @Sendable () async throws -> String?

        public init(id: String, title: String, runsAtLaunch: Bool = false, perform: @escaping @Sendable () async throws -> String?) {
            self.id = id
            self.title = title
            self.runsAtLaunch = runsAtLaunch
            self.perform = perform
        }

        public static func == (lhs: Action, rhs: Action) -> Bool { lhs.id == rhs.id }
        public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    public var components: [Component]
    /// How the integration connects to the agent, one or two sentences under the components; nil shows none.
    public var summary: String?
    /// Why the components could not be read; shown under them.
    public var problem: String?
    /// What the user must do for a change to take effect, e.g. restart running sessions; nil when nothing.
    public var notice: String?
    public var installer: Installer?
    /// Changes still to make; empty when everything is in place.
    public var actions: [Action]

    public init(
        components: [Component] = [], summary: String? = nil, problem: String? = nil, notice: String? = nil,
        installer: Installer? = nil, actions: [Action] = []
    ) {
        self.components = components
        self.summary = summary
        self.problem = problem
        self.notice = notice
        self.installer = installer
        self.actions = actions
    }
}

/// The integrations of the app, keyed by kind. Pure value; the composition root builds it once.
///
/// Contract:
/// - One integration per kind; a later registration of the same kind replaces the earlier one.
/// - `session(for:)` returns nil for panes without agent, of an unregistered kind, or without known session.
public struct AgentRegistry: Sendable {
    public private(set) var integrations: [AgentKind: any AgentIntegration] = [:]
    /// Registration order, for settings.
    public private(set) var kinds: [AgentKind] = []

    public init(_ integrations: [any AgentIntegration] = []) {
        for integration in integrations { register(integration) }
    }

    public mutating func register(_ integration: any AgentIntegration) {
        if integrations[integration.kind] == nil { kinds.append(integration.kind) }
        integrations[integration.kind] = integration
    }

    public func integration(for kind: AgentKind?) -> (any AgentIntegration)? {
        kind.flatMap { integrations[$0] }
    }

    public func sessionID(of agent: Agent) -> AgentSessionID? {
        integration(for: agent.kind)?.sessionID(of: agent)
    }

    public func session(for agent: Agent) -> (any AgentSession)? {
        guard let integration = integration(for: agent.kind), let id = integration.sessionID(of: agent) else { return nil }
        return integration.session(id, pane: agent.id)
    }
}
