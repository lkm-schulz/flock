import AgentKit
import Foundation
import HerdrKit
import KeymapKit
import Synchronization

/// `AgentIntegration` for Codex over the Codex app-server daemon of one `CODEX_HOME`.
///
/// Contract:
/// - One `CodexClient` per integration, shared by every session. `session(_:pane:)` returns a session that follows
///   the placement of the thread (`CodexThreadSession`): live while the daemon has the thread loaded, read-only over the
///   rollout file while the daemon does not hold it, and without controls while the placement is pending (daemon
///   reachable but threads not listed yet, or unreachable for another reason than a missing socket).
///   A thread outside the daemon counts as embedded only on evidence: `session_meta.source` of its rollout names an
///   embedded app-server (`CodexThreadOrigin`). A thread the daemon created but does not hold is disconnected (the
///   daemon restarted or stopped under its TUI); one without rollout is unrecorded. Origins are read again every
///   `rolloutRescan` while unknown, and a found origin updates the placement.
///   The integration never resumes a thread the daemon does not hold: that would load it headless in the daemon, beside
///   the TUI that owns it. It follows the thread again once a TUI loads it (`thread/started`). A failed listing keeps the placement pending, shows its reason
///   (`sessionProblem`, `pendingReason`) and repeats with backoff; thread events during a listing apply on top of it.
///   A thread that `thread/read` cannot describe stays in the daemon placement.
/// - The integration starts or restarts a Codex daemon only on explicit user action: the `Restart Codex Daemon` action
///   of the session problem while the daemon is orphaned (`CodexClient.Server.orphaned`: its process runs, its socket
///   is gone). The action checks again that the same daemon is still orphaned before it restarts it with
///   `CodexDaemonControl.restart()`; otherwise it changes nothing. A TUI or the user starts the daemon in every other
///   case.
/// - `followSessionChanges` matches Codex panes to daemon threads with `CodexThreadResolver`, reports each new match
///   to Herdr (`pane.report_agent_session`) when a Herdr transport is given, and refreshes the store on every change.
///   Own reports persist in `reportsURL`, so after a restart a stale report of ours still never pins a pane. Panes
///   present at the first resolve have an unknown detection time.
///   `sessionID(of:)` answers from the latest match (nil while unresolved), and from the session Herdr reports before
///   the first match.
/// - `resolution(of:)` gives the reason a pane stays unmatched; `sessionProblem(of:)` gives it to the chat, or the
///   reason the app-server is unreachable; an orphaned daemon comes first, for every Codex pane.
/// - `installTerminalTitle()` adds `thread-id` to `tui.terminal_title` of `CODEX_HOME`; a running TUI picks it up on
///   restart only. `setup()` offers it as an action that runs at launch while `CODEX_HOME` exists and the title lacks
///   the thread id, and reports a restart notice after it changed the config. Its notice also carries a version
///   mismatch of the app-server (`CodexClient.versionMismatch`).
/// - `displayTitle(_:)` drops the thread id segment from a terminal title.
/// - `activities()` reports the activity of every root thread the daemon holds (`RootActivities`), without resuming
///   any thread: from the loaded-thread listing after each connect and the thread notifications every client
///   receives; parents of other threads from the shared lineage (primed by the listing), statuses of found subagent
///   threads from `thread/read`. Empty while disconnected. Starts tracking like `session(_:pane:)`.
public final class CodexIntegration: AgentIntegration {
    public var kind: AgentKind { .codex }
    public var displayName: String { "Codex" }
    /// The Codex TUI quits on a single Ctrl+C or Ctrl+D with an empty composer (`docs/research/chat-keys.md`).
    public var terminalExitKeys: TerminalExitKeys? { TerminalExitKeys(interruptPresses: 1, exitPresses: 1) }
    public var chatKeySettings: (any ChatKeySettings)? { CodexChatKeySettings(codexHome: codexHome) }
    /// The `[tui.keymap]` tables of `config.toml` in `codexHome` (read only, followed live) and the fixed bindings Esc
    /// and Shift+Tab, so Escape routes at window level as in other agent chats.
    public var keymaps: (any AgentKeymapSource)? {
        let url = TerminalTitleConfig.configURL(codexHome: codexHome)
        return CodexAgentKeymapSource(
            FileCodexKeymapSource(configURL: url), configPath: (url.path as NSString).abbreviatingWithTildeInPath
        )
    }

    public let codexHome: URL
    let client: CodexClient
    /// Parents of daemon threads, shared by the thread cores so each thread is read once (`CodexThreadLineage`).
    private let lineage: CodexThreadLineage
    private let daemon: (any CodexDaemonControl)?
    private let herdr: (any HerdrTransport)?
    /// The TUI in the pane of a daemon thread; nil without Herdr transport, so daemon sessions lack terminal controls.
    let terminal: CodexTerminal?
    private let pollInterval: Duration
    private let retryDelay: Duration
    private let reportLog: CodexReportLog
    private let dismissalStore: CodexQuestionDismissals
    private let now: @Sendable () -> Date
    private let state = Mutex(State())
    /// Ticks after anything a placement depends on changed.
    private let placementChanges = Subscribers<Void>()
    private let activitySubscribers = Subscribers<[AgentSessionID: SessionActivity]>()

    private struct State {
        /// Ids of the threads the daemon holds, user threads and threads `thread/read` could not describe; nil while
        /// unknown (daemon not reached or threads not listed yet).
        var loadedIDs: Set<String>?
        /// Loaded user threads by id, for the resolver.
        var threads: [String: WireThread] = [:]
        /// Reason the last listing failed; cleared by the next listing or a disconnect.
        var listingFailure: String?
        /// Thread events received while `loadedIDs` is nil, applied in order after the listing.
        var journal: [CodexClient.Event] = []
        var resolutions: [PaneID: CodexThreadResolver.Resolution] = [:]
        var ownReports: [PaneID: String] = [:]
        /// When each Codex pane was first seen; nil for panes present at the first resolve (`resolvedOnce`).
        var firstSeen: [PaneID: Date?] = [:]
        var resolvedOnce = false
        var cores: [String: WeakCore] = [:]
        var tracker: Task<Void, Never>?
        var refresh: Task<Void, Never>?
        var originTicker: Task<Void, Never>?
        /// The terminal title setup changed the config during this run, so running TUIs need a restart.
        var titleInstalled = false
        /// Ids of recorded threads from rollout file names, and when they were scanned; a scan walks all of
        /// `sessions`, so it repeats rarely.
        var recorded: (ids: Set<String>, scanned: Date)?
        /// Origins found in rollout files; an origin never changes.
        var origins: [String: CodexThreadOrigin] = [:]
        /// Threads whose rollout told no origin yet, and when it was read.
        var unknownOrigins: [String: Date] = [:]
        /// `rewoundPrompts(of:)` per thread.
        var rewoundPrompts: [String: [(id: String, text: String)]] = [:]
        /// Async questions dismissed per thread (`CodexQuestionDismissals`), handed to each new core of the thread.
        var dismissals: [CodexQuestionDismissals.Entry] = []
        var rootActivities = RootActivities()
        /// `rootActivities.activities` as last published.
        var activities: [String: SessionActivity] = [:]
    }

    private struct WeakCore {
        weak var core: CodexThreadCore?
    }

    /// `herdr` receives the session reports; nil reports nothing (tests, or a Herdr without the method).
    /// `reportsURL` keeps the sessions HerdrView reported to Herdr across restarts; nil keeps them in memory only. A
    /// stale entry only makes the resolver distrust a Herdr report equal to it for that pane.
    /// `dismissalsURL` keeps the async questions dismissed in the app across restarts; nil keeps them for the run.
    public convenience init(
        codexHome: URL = CodexIntegration.defaultCodexHome, herdr: (any HerdrTransport)? = nil, reportsURL: URL? = nil,
        dismissalsURL: URL? = nil
    ) {
        let daemon = CodexDaemon(codexHome: codexHome)
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: codexHome), orphanedDaemon: daemon.runningPID)
        self.init(codexHome: codexHome, client: client, daemon: daemon, herdr: herdr, reportsURL: reportsURL, dismissalsURL: dismissalsURL)
    }

    /// `daemon` restarts an orphaned daemon; nil offers no restart. The client finds the orphan (`orphanedDaemon`).
    init(
        codexHome: URL, client: CodexClient, daemon: (any CodexDaemonControl)? = nil, herdr: (any HerdrTransport)?, reportsURL: URL? = nil,
        dismissalsURL: URL? = nil, pollInterval: Duration = .milliseconds(500), retryDelay: Duration = .seconds(2),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.codexHome = codexHome
        self.client = client
        lineage = CodexThreadLineage(client: client)
        self.daemon = daemon
        self.herdr = herdr
        terminal = herdr.map { CodexTerminal(transport: $0) }
        self.pollInterval = pollInterval
        self.retryDelay = retryDelay
        self.now = now
        reportLog = CodexReportLog(url: reportsURL)
        do {
            let reports = try reportLog.load()
            state.withLock { $0.ownReports = reports }
        } catch {
            client.log("codex: reading \(reportsURL?.path ?? "") failed, starting without earlier reports: \(error)")
        }
        dismissalStore = CodexQuestionDismissals(url: dismissalsURL)
        do {
            let dismissals = try dismissalStore.load()
            state.withLock { $0.dismissals = dismissals }
        } catch {
            client.log("codex: reading \(dismissalsURL?.path ?? "") failed, dismissed questions show again: \(error)")
        }
    }

    deinit {
        let tasks = state.withLock { [$0.tracker, $0.refresh, $0.originTicker] }
        for task in tasks { task?.cancel() }
        placementChanges.finish()
        activitySubscribers.finish()
        client.stop()
    }

    /// `$CODEX_HOME`, else `~/.codex`.
    public static var defaultCodexHome: URL {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty { return URL(filePath: home) }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
    }

    // MARK: AgentIntegration

    public func sessionID(of agent: Agent) -> AgentSessionID? {
        guard agent.kind == kind else { return nil }
        guard let resolution = state.withLock({ $0.resolutions[agent.id] }) else { return AgentSessionID(agent) }
        return resolution.threadID.map { AgentSessionID(kind: kind, value: $0) }
    }

    public func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession {
        startTracking()
        return CodexThreadSession(id: id, pane: pane, integration: self)
    }

    /// Read-only reason of a thread outside the daemon.
    static let embeddedReason = "This Codex runs without the app-server daemon; send prompts and answer approvals in the terminal."
    /// Read-only reason of a thread outside the daemon without rollout file.
    static let unrecordedReason =
        "The Codex app-server daemon does not hold this thread; send prompts in the terminal. The chat follows once Codex records it."

    /// Read-only reason of a thread the daemon created but no longer holds.
    static func disconnectedReason(thread: String) -> String {
        "The Codex app-server restarted (after an update, for example) and the terminal session lost this thread. "
            + "When Codex reconnects or you run codex resume \(thread) in the terminal, the chat continues."
    }
    /// Read-only reason while the placement of a thread is not known and no listing failed.
    static let waitingReason = "Waiting for the Codex app-server to list its threads."

    /// Read-only reason while the placement of a thread is not known: the listing failure, else `waitingReason`.
    var pendingReason: String {
        state.withLock { $0.listingFailure }.map(Self.listingReason) ?? Self.waitingReason
    }

    static func listingReason(_ failure: String) -> String {
        "The Codex app-server did not list its threads: \(failure). Retrying."
    }

    /// Where `threadID` runs, from the client state, the loaded threads and the origin of the thread.
    func placement(of threadID: String) -> CodexThreadPlacement {
        if !client.server.isAbsent {
            let loaded = state.withLock { $0.loadedIDs }
            guard let loaded else { return .pending }
            if loaded.contains(threadID) { return .daemon }
        }
        switch origin(of: threadID) {
        case .embedded?: return .embedded
        case .daemon?: return .disconnected
        case nil: return .unrecorded
        }
    }

    /// Origin of `threadID` from its rollout file; a miss is read again after `rolloutRescan`.
    private func origin(of threadID: String) -> CodexThreadOrigin? {
        let now = now()
        let cached = state.withLock { state -> CodexThreadOrigin?? in
            if let origin = state.origins[threadID] { return .some(origin) }
            if let read = state.unknownOrigins[threadID], now.timeIntervalSince(read) < Self.rolloutRescan { return .some(nil) }
            return nil
        }
        if let cached { return cached }
        let origin = RolloutSession.origin(thread: threadID, codexHome: codexHome)
        state.withLock { state in
            if let origin {
                state.origins[threadID] = origin
                state.unknownOrigins[threadID] = nil
            } else {
                state.unknownOrigins[threadID] = now
            }
        }
        return origin
    }

    /// Ticks the placements while a thread asked for lately has no known origin, so its placement follows a rollout
    /// that appears. A thread nobody asked for during `originInterest` is dropped.
    private func tickUnknownOrigins() {
        let now = now()
        let waiting = state.withLock { state in
            state.unknownOrigins = state.unknownOrigins.filter { now.timeIntervalSince($0.value) < Self.originInterest }
            return !state.unknownOrigins.isEmpty
        }
        if waiting { placementChanges.yield(()) }
    }

    private static let originInterest: TimeInterval = 30

    /// The placement of `threadID` now and after each change; ends with the integration.
    func placements(of threadID: String) -> AsyncStream<CodexThreadPlacement> {
        let changes = placementChanges.stream()
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                var last = self?.placement(of: threadID)
                if let last { continuation.yield(last) }
                do {
                    for try await _ in changes {
                        guard let placement = self?.placement(of: threadID) else { break }
                        if placement != last { continuation.yield(placement) }
                        last = placement
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The session that serves `id` at `placement`; nil while pending.
    func backend(_ placement: CodexThreadPlacement, id: AgentSessionID, pane: PaneID) -> (any AgentSession)? {
        switch placement {
        case .pending:
            return nil
        case .embedded, .disconnected, .unrecorded:
            return RolloutSession(id: id, pane: pane, codexHome: codexHome, endsOpenTurn: placement == .disconnected)
        case .daemon:
            return liveSession(id: id, pane: pane)
        }
    }

    /// The daemon session of `id`, sharing the live core of the thread.
    func liveSession(id: AgentSessionID, pane: PaneID) -> CodexSession {
        state.withLock { state in
            if let core = state.cores[id.value]?.core { return CodexSession(core: core, pane: pane) }
            let thread = id.value
            let core = CodexThreadCore(
                threadID: thread, client: client, lineage: lineage, now: now, unloaded: { [weak self] in self?.threadNotLoaded($0) },
                reverted: { [weak self] in self?.noteRewind(of: $0, prompts: $1) },
                dismissedQuestions: Set(state.dismissals.first { $0.thread == thread }?.questions ?? []),
                dismissed: { [weak self] in self?.noteDismissal(of: thread, questions: $0) }
            )
            state.cores = state.cores.filter { $0.value.core != nil }
            state.cores[id.value] = WeakCore(core: core)
            return CodexSession(core: core, pane: pane)
        }
    }

    /// Text prompts of `threadID` known before its latest rewind, oldest first, for the composer takeover: a rewind
    /// reloads the history without the prompt the TUI prefills. Kept by the integration, since the core of a thread may
    /// go away while the reverted thread reports `notLoaded`.
    func rewoundPrompts(of threadID: String) -> [(id: String, text: String)] {
        state.withLock { $0.rewoundPrompts[threadID] } ?? []
    }

    /// Notes the text prompts the live core of `threadID` knows before a rewind; nothing without live core.
    func noteRewind(of threadID: String) {
        guard let prompts = state.withLock({ $0.cores[threadID]?.core })?.textPrompts else { return }
        noteRewind(of: threadID, prompts: prompts)
    }

    /// Adds `prompts` after the ones noted before, each id once: a core created while the thread reported `notLoaded`
    /// may know the history only without the rewound prompt.
    private func noteRewind(of threadID: String, prompts: [(id: String, text: String)]) {
        state.withLock { state in
            var noted = state.rewoundPrompts[threadID] ?? []
            let ids = Set(noted.map(\.id))
            noted += prompts.filter { !ids.contains($0.id) }
            state.rewoundPrompts[threadID] = Array(noted.suffix(Self.rewoundPromptLimit))
        }
    }

    static let rewoundPromptLimit = 200

    /// Keeps async questions dismissed in a core of `threadID` for later cores of the thread and later runs.
    private func noteDismissal(of threadID: String, questions: Set<String>) {
        let dismissals = state.withLock { state in
            state.dismissals = CodexQuestionDismissals.adding(questions, of: threadID, to: state.dismissals)
            return state.dismissals
        }
        do {
            try dismissalStore.save(dismissals)
        } catch {
            client.log("codex: saving dismissed questions failed; after a restart they show again: \(error)")
        }
    }

    /// A core found its thread missing from the daemon: the loaded list was stale.
    private func threadNotLoaded(_ threadID: String) {
        state.withLock { _ = $0.loadedIDs?.remove(threadID) }
        placementChanges.yield(())
    }

    @MainActor public func followSessionChanges(store: any HerdrSessionStore) async {
        startTracking()
        while !Task.isCancelled {
            if await resolve(store.snapshot.agents) { await store.refresh() }
            try? await Task.sleep(for: pollInterval)
        }
    }

    public func setup() async -> IntegrationSetup {
        let binary = ExecutableLookup.find("codex")
        let socket = UnixWebSocketTransport.socketURL(codexHome: codexHome).path
        let daemonState: IntegrationSetup.Component.State
        do {
            _ = try await client.request("thread/loaded/list")
            daemonState = .installed(path: socket)
        } catch {
            if case let .orphaned(pid) = client.server {
                daemonState = .broken(path: socket, reason: "daemon pid \(pid) runs without its socket")
            } else {
                daemonState = FileManager.default.fileExists(atPath: socket)
                    ? .broken(path: socket, reason: CodexClient.reason(error))
                    : .missing
            }
        }
        let config = TerminalTitleConfig.configURL(codexHome: codexHome).path
        let status = TerminalTitleConfig.status(codexHome: codexHome)
        let title: IntegrationSetup.Component.State = switch status {
        case .installed: .installed(path: config)
        case .missing: .missing
        case let .refused(reason): .broken(path: config, reason: reason)
        }
        let restart = state.withLock { $0.titleInstalled }
        let notice = [restart ? Self.restartNotice : nil, client.versionMismatch].compactMap(\.self).joined(separator: " ")
        return IntegrationSetup(components: [
            .init(
                id: "codex", title: "Codex CLI", detail: "Runs the Codex TUI in Herdr panes",
                state: binary.map { .installed(path: $0) } ?? .missing
            ),
            .init(
                id: "daemon", title: "Codex app-server daemon",
                detail: "Serves the chat; start it with codex app-server daemon start", state: daemonState
            ),
            .init(
                id: "terminal-title", title: "Thread id in terminal title",
                detail: "Matches each pane to its thread exactly; a running Codex picks it up on restart", state: title
            ),
        ], notice: notice.isEmpty ? nil : notice, actions: setupActions(titleStatus: status))
    }

    static let restartNotice = "Restart running Codex sessions to apply the terminal title."

    private func setupActions(titleStatus: TerminalTitleConfig.Status) -> [IntegrationSetup.Action] {
        var actions = titleStatus == .missing && hasCodexHome ? [titleAction] : []
        if case let .orphaned(pid) = client.server, let daemon { actions.append(restartAction(pid: pid, daemon: daemon)) }
        return actions
    }

    /// The app never creates a Codex config for a user without Codex.
    private var hasCodexHome: Bool { FileManager.default.fileExists(atPath: codexHome.path) }

    private var titleAction: IntegrationSetup.Action {
        IntegrationSetup.Action(id: "terminal-title", title: "Add Thread ID to Terminal Title", runsAtLaunch: true) { [weak self] in
            guard let self, self.hasCodexHome else { return nil }
            return try self.installTerminalTitle() ? Self.restartNotice : nil
        }
    }

    /// Adds `thread-id` to `tui.terminal_title` in the config of `codexHome`; returns whether the file changed.
    /// Throws `AgentError.rejected` with the reason when the config cannot be edited.
    @discardableResult
    public func installTerminalTitle() throws -> Bool {
        let changed = try TerminalTitleConfig.apply(codexHome: codexHome)
        if changed { state.withLock { $0.titleInstalled = true } }
        return changed
    }

    public func displayTitle(_ title: String) -> String {
        TerminalTitle.displayTitle(title)
    }

    public func sessionProblem(of agent: Agent) -> SessionProblem? {
        guard agent.kind == kind else { return nil }
        let server = client.server
        if case let .orphaned(pid) = server {
            return SessionProblem(Self.orphanedReason(pid: pid), action: daemon.map { restartAction(pid: pid, daemon: $0) })
        }
        if server == .unreachable, let failure = client.failure {
            return SessionProblem("The Codex app-server is not reachable: \(failure). Start it with codex app-server daemon start.")
        }
        if let failure = state.withLock({ $0.listingFailure }) { return SessionProblem(Self.listingReason(failure)) }
        guard case let .unresolved(reason)? = resolution(of: agent.id) else { return nil }
        return SessionProblem(reason)
    }

    static func orphanedReason(pid: Int32) -> String {
        "The Codex app-server daemon (pid \(pid)) is running without its socket, so this app and new Codex sessions "
            + "can't reach it. After a restart, Codex sessions that still show Reconnecting to server… need a restart too."
    }

    static let restartActionID = "restart-daemon"

    private func restartAction(pid: Int32, daemon: any CodexDaemonControl) -> IntegrationSetup.Action {
        IntegrationSetup.Action(id: Self.restartActionID, title: "Restart Codex Daemon") { [weak self] in
            try await self?.restartOrphanedDaemon(pid: pid, daemon: daemon)
            return nil
        }
    }

    /// Restarts the daemon when `pid` is still the orphaned daemon; does nothing once a client reconnected, the daemon
    /// exited or another daemon took its place.
    func restartOrphanedDaemon(pid: Int32, daemon: any CodexDaemonControl) async throws {
        guard client.server == .orphaned(pid: pid), daemon.runningPID() == pid else {
            client.log("codex: daemon pid \(pid) is no longer orphaned, restart skipped")
            return
        }
        client.log("codex: restarting orphaned daemon pid \(pid)")
        do {
            try await daemon.restart()
        } catch {
            throw AgentError.rejected("Couldn't restart the Codex daemon: \(CodexClient.reason(error))")
        }
    }

    /// The latest match of `pane`; nil before `followSessionChanges` saw it.
    public func resolution(of pane: PaneID) -> CodexThreadResolver.Resolution? {
        state.withLock { $0.resolutions[pane] }
    }

    // MARK: Resolution

    /// Resolves the Codex panes of `agents`; true when a match changed.
    func resolve(_ agents: [Agent]) async -> Bool {
        let codex = agents.filter { $0.kind == kind }
        let (inputs, loaded) = state.withLock { state -> ([CodexThreadResolver.PaneInput], [WireThread]) in
            let panes = Set(codex.map(\.id))
            state.firstSeen = state.firstSeen.filter { panes.contains($0.key) }
            // Own reports stay for panes gone from this snapshot: a snapshot taken before Herdr listed its panes must
            // not drop them, and a stale entry only hides a Herdr report equal to one HerdrView sent itself.
            let known = state.resolvedOnce
            if !agents.isEmpty { state.resolvedOnce = true }
            let inputs = codex.map { agent in
                let detected: Date? = state.firstSeen[agent.id] ?? (known ? now() : nil)
                state.firstSeen[agent.id] = detected
                return CodexThreadResolver.PaneInput(
                    pane: agent.id, terminalTitle: agent.terminalTitle, cwd: agent.foregroundCWD ?? agent.cwd,
                    herdrSession: agent.session.flatMap { $0.agent == kind.rawValue ? $0.sessionID : nil },
                    ownReport: state.ownReports[agent.id], detected: detected
                )
            }
            let loaded = state.loadedIDs ?? []
            return (inputs, state.threads.values.filter { loaded.contains($0.id) })
        }
        let threads = loaded.map {
            CodexThreadResolver.LoadedThread(id: $0.id, cwd: $0.cwd, created: $0.createdAt.map(Date.init(timeIntervalSince1970:)))
        }
        let resolutions = CodexThreadResolver.resolve(inputs, loaded: threads, unloaded: recordedThreads(prefix:))
        let changed = state.withLock { state in
            defer { state.resolutions = resolutions }
            return state.resolutions != resolutions
        }
        for input in inputs {
            guard let id = resolutions[input.pane]?.threadID, id != input.herdrSession, id != input.ownReport else { continue }
            await report(id, pane: input.pane)
        }
        return changed
    }

    /// Ids of the recorded threads (rollout files) that start with `prefix`.
    private func recordedThreads(prefix: String) -> Set<String> {
        let now = now()
        let cached = state.withLock { state in
            state.recorded.flatMap { now.timeIntervalSince($0.scanned) < Self.rolloutRescan ? $0.ids : nil }
        }
        let ids = cached ?? RolloutSession.threadIDs(codexHome: codexHome)
        if cached == nil { state.withLock { $0.recorded = (ids, now) } }
        return ids.filter { $0.hasPrefix(prefix) }
    }

    private static let rolloutRescan: TimeInterval = 3

    private func report(_ threadID: String, pane: PaneID) async {
        guard let herdr else { return }
        do {
            _ = try await herdr.request(method: "pane.report_agent_session", params: [
                "pane_id": .string(pane.rawValue), "source": "herdr:codex", "agent": .string(kind.rawValue),
                "seq": .int(Int(now().timeIntervalSince1970 * 1_000_000_000)), "agent_session_id": .string(threadID),
            ])
            let reports = state.withLock { state in
                state.ownReports[pane] = threadID
                return state.ownReports
            }
            do {
                try reportLog.save(reports)
            } catch {
                client.log("codex: saving reported threads failed; after a restart the report of pane \(pane.rawValue) may pin it: \(error)")
            }
        } catch {
            client.log("codex: reporting thread \(threadID) of pane \(pane.rawValue) to Herdr failed: \(error.localizedDescription)")
        }
    }

    // MARK: Loaded Threads

    private func startTracking() {
        client.start()
        state.withLock { state in
            guard state.tracker == nil else { return }
            let events = client.events()
            state.tracker = Task.detached { [weak self] in
                for await event in events {
                    guard let self else { return }
                    self.track(event)
                }
            }
            state.originTicker = Task.detached { [weak self, pollInterval] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: pollInterval * 6)
                    guard let self else { return }
                    self.tickUnknownOrigins()
                }
            }
        }
    }

    private func track(_ event: CodexClient.Event) {
        trackActivity(event)
        switch event {
        case .connected:
            let task = Task { [weak self] in
                guard let self else { return }
                await self.reloadLoadedThreads()
            }
            state.withLock { state in
                state.refresh?.cancel()
                state.refresh = task
            }
        case .disconnected:
            state.withLock { state in
                state.refresh?.cancel()
                state.loadedIDs = nil
                state.journal = []
                state.listingFailure = nil
            }
        case .notification("thread/started", _), .notification("thread/closed", _), .notification("thread/status/changed", _):
            let (changed, unlisted) = state.withLock { state -> (Bool, String?) in
                guard state.loadedIDs != nil else {
                    state.journal.append(event)
                    return (false, nil)
                }
                return (Self.apply(event, to: &state, log: client.log), Self.unlistedLoad(event, in: state))
            }
            if let unlisted { describeLoaded(unlisted) }
            guard changed else { return }
        default:
            return
        }
        placementChanges.yield(())
    }

    /// Applies a thread event to the loaded threads; true when it changed them.
    private static func apply(_ event: CodexClient.Event, to state: inout State, log: (String) -> Void) -> Bool {
        guard case let .notification(method, params) = event else { return false }
        switch method {
        case "thread/started":
            let thread: WireThread
            do {
                thread = try params.decode(WireThreadEvent.self).thread
            } catch {
                log("codex: cannot read thread/started: \(error)")
                return false
            }
            guard thread.isUserThread else { return false }
            state.loadedIDs?.insert(thread.id)
            state.threads[thread.id] = thread
            return true
        case "thread/closed":
            guard let id = params["threadId"]?.stringValue else { return false }
            return state.loadedIDs?.remove(id) != nil
        case "thread/status/changed":
            guard let id = params["threadId"]?.stringValue, let type = params["status"]?["type"]?.stringValue else { return false }
            if type == "notLoaded" { return state.loadedIDs?.remove(id) != nil }
            // `thread/revert` unloads and loads the thread again without `thread/started`; a user thread known from
            // before with any other status is loaded.
            guard state.threads[id]?.isUserThread == true else { return false }
            return state.loadedIDs?.insert(id).inserted == true
        default:
            return false
        }
    }

    /// Id of a thread that `event` reports loaded although this connection never described it: a TUI reattaching after
    /// a daemon restart loads its thread with a status change only, without `thread/started` (live, 0.174.0).
    private static func unlistedLoad(_ event: CodexClient.Event, in state: State) -> String? {
        guard case let .notification("thread/status/changed", params) = event,
              let id = params["threadId"]?.stringValue, params["status"]?["type"]?.stringValue != "notLoaded",
              state.threads[id] == nil, state.loadedIDs?.contains(id) == false
        else { return nil }
        return id
    }

    /// Reads `id` and adds it to the loaded threads when it is a loaded user thread; a failed read is logged only, since
    /// the next listing after a reconnect covers the thread again.
    private func describeLoaded(_ id: String) {
        Task { [weak self] in
            guard let self else { return }
            let thread: WireThread
            do {
                let reply = try await client.request("thread/read", ["threadId": .string(id)])
                thread = try (reply["thread"] ?? .null).decode(WireThread.self)
            } catch {
                client.log("codex: reading thread \(id) after its status change failed: \(CodexClient.reason(error))")
                return
            }
            guard thread.isUserThread, thread.status?.type != "notLoaded" else { return }
            let changed = state.withLock { state -> Bool in
                guard state.loadedIDs != nil else { return false }
                state.threads[id] = thread
                return state.loadedIDs?.insert(id).inserted == true
            }
            if changed { placementChanges.yield(()) }
        }
    }

    /// Lists the loaded threads until it succeeds or the connection drops; each failure shows as `listingFailure`.
    private func reloadLoadedThreads() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let (ids, threads, described) = try await listLoadedThreads()
                guard !Task.isCancelled else { return }
                for thread in described.values { lineage.record(thread.parentThreadId, of: thread.id) }
                let (unlisted, lookups) = state.withLock { state -> ([String], Set<ThreadActivity.Lookup>) in
                    state.loadedIDs = ids
                    state.threads = threads
                    state.listingFailure = nil
                    var lookups = state.rootActivities.listed(Array(described.values), loaded: Set(described.keys))
                    var unlisted: [String] = []
                    for event in state.journal {
                        _ = Self.apply(event, to: &state, log: client.log)
                        if let id = Self.unlistedLoad(event, in: state) { unlisted.append(id) }
                        if case let .notification(method, params) = event, RootActivities.methods.contains(method) {
                            lookups.formUnion((try? state.rootActivities.handle(method: method, params: params)) ?? [])
                        }
                    }
                    state.journal = []
                    return (unlisted, lookups)
                }
                publishActivities()
                for lookup in lookups { performActivityLookup(lookup) }
                for id in Set(unlisted) { describeLoaded(id) }
                placementChanges.yield(())
                return
            } catch {
                guard !Task.isCancelled, !client.isStopped else { return }
                let reason = CodexClient.reason(error)
                client.log("codex: listing loaded threads failed: \(reason)")
                state.withLock { $0.listingFailure = reason }
                placementChanges.yield(())
                guard (try? await Task.sleep(for: retryDelay * (1 << min(attempt, 4)))) != nil else { return }
                attempt += 1
            }
        }
    }

    /// Ids of the loaded threads that may run in a pane, the user threads among them, and every loaded thread
    /// `thread/read` described. A thread `thread/read` cannot describe (server error or unknown shape) stays loaded
    /// without metadata; a transport failure fails the listing.
    private func listLoadedThreads() async throws -> (Set<String>, [String: WireThread], [String: WireThread]) {
        var ids: [String] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await client.request("thread/loaded/list", .object(params)).decode(WirePage<String>.self)
            ids += page.data
            cursor = page.nextCursor
        } while cursor != nil
        var loaded: Set<String> = []
        var threads: [String: WireThread] = [:]
        var described: [String: WireThread] = [:]
        for id in ids {
            let thread: WireThread
            do {
                let reply = try await client.request("thread/read", ["threadId": .string(id)])
                thread = try (reply["thread"] ?? .null).decode(WireThread.self)
            } catch let error as CodexServerError {
                client.log("codex: reading loaded thread \(id) failed, keeping it without details: \(error.message)")
                loaded.insert(id)
                continue
            } catch let error as DecodingError {
                client.log("codex: cannot read loaded thread \(id), keeping it without details: \(error)")
                loaded.insert(id)
                continue
            }
            described[id] = thread
            guard thread.isUserThread else { continue }
            loaded.insert(id)
            threads[id] = thread
        }
        return (loaded, threads, described)
    }

    // MARK: Activities

    public func activities() -> AsyncStream<[AgentSessionID: SessionActivity]> {
        startTracking()
        let current = state.withLock { $0.activities }
        return activitySubscribers.stream(initial: [Self.keyed(current)]).nonThrowing()
    }

    private static func keyed(_ activities: [String: SessionActivity]) -> [AgentSessionID: SessionActivity] {
        Dictionary(uniqueKeysWithValues: activities.map { (AgentSessionID(kind: .codex, value: $0.key), $0.value) })
    }

    /// Applies `event` to the root activities; events before the first listing wait in the journal (`reloadLoadedThreads`).
    private func trackActivity(_ event: CodexClient.Event) {
        switch event {
        case .disconnected:
            state.withLock { $0.rootActivities.reset() }
        case let .notification(method, params) where RootActivities.methods.contains(method):
            let lookups = state.withLock { state -> Set<ThreadActivity.Lookup> in
                guard state.loadedIDs != nil else { return [] }
                do {
                    return try state.rootActivities.handle(method: method, params: params)
                } catch {
                    client.log("codex: cannot read \(method) for the activity of root threads: \(error)")
                    return []
                }
            }
            for lookup in lookups { performActivityLookup(lookup) }
        default:
            return
        }
        publishActivities()
    }

    /// Performs one lookup of the root activities; a failed lookup counts as failed (parent) or unknown (status).
    private func performActivityLookup(_ lookup: ThreadActivity.Lookup) {
        Task { [weak self] in
            guard let self else { return }
            var next: Set<ThreadActivity.Lookup> = []
            switch lookup {
            case let .parent(thread):
                do {
                    let parent = try await lineage.parent(of: thread)
                    next = state.withLock { $0.rootActivities.parent(parent, of: thread) }
                } catch {
                    client.log("codex: looking up the parent of thread \(thread) failed: \(CodexClient.reason(error))")
                    state.withLock { $0.rootActivities.lookupFailed(thread) }
                }
            case let .status(thread):
                let status: WireThreadStatus?
                do {
                    let reply = try await client.request("thread/read", ["threadId": .string(thread)])
                    status = try (reply["thread"] ?? .null).decode(WireThread.self).status
                } catch {
                    client.log("codex: reading thread \(thread) for root activities failed: \(CodexClient.reason(error))")
                    status = nil
                }
                state.withLock { $0.rootActivities.readStatus(thread, status) }
            }
            publishActivities()
            for lookup in next { performActivityLookup(lookup) }
        }
    }

    private func publishActivities() {
        let changed = state.withLock { state -> [String: SessionActivity]? in
            let activities = state.rootActivities.activities
            guard activities != state.activities else { return nil }
            state.activities = activities
            return activities
        }
        if let changed { activitySubscribers.yield(Self.keyed(changed)) }
    }
}
