import AgentKit
import CodexKit
import Foundation
import HerdrKit

package actor SessionEngine {
    private let terminals: any HandoffTerminals
    private let search: MessageIndex
    private var writes: Task<Void, Never>?
    private let file: RecoveryFile<Catalog>
    private let claudeTrust: ClaudeTrust?
    private var pendingReloads: [String: (folder: ClaudeFolder, settings: [AgentSetting])] = [:]
    private let factory: @Sendable (Provider) throws -> any AgentRuntime
    private let generateTitle: @Sendable (String) async throws -> String?
    private let activity = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private(set) var state = Catalog() {
        didSet { activity.continuation.yield() }
    }

    package var activityChanges: AsyncStream<Void> { activity.stream }
    package var menuActivity: MenuActivity { MenuActivity(reportingPause(state), error: persistenceError) }

    package func savePendingChanges() throws {
        // A failed restore leaves an empty in-memory catalog. Never save it over the original.
        if loaded, persistenceError != nil { try save() }
    }

    /// Stops the agent processes before the service exits. Saved turns stay `running`, so the next start offers to
    /// continue them. Codex turns keep running in the Codex daemon, except paused ones, which end.
    package func stopAgents() async {
        recordTurnActivity()
        await endAccountTasks()
        await stopPausedAgents()
        for id in Array(sessions.keys) { await disconnect(id) }
    }

    /// How far the saved time of the latest activity can lag behind while a turn runs, because not every event is saved.
    var turnActivityLag: TimeInterval = 300

    private func recordTurnActivity() {
        let running = sessions.keys.filter { state.session($0)?.turn == .running }
        guard !running.isEmpty else { return }
        do {
            for id in running { try state.update(id) { $0.turnActivity = turnActivity(of: $0) } }
            try save()
        } catch {
            // The service exits next, so nobody reads `persistenceError` anymore.
            FileHandle.standardError.write(Data("flockd: time of the latest activity not saved: \(error.localizedDescription)\n".utf8))
        }
    }

    private func turnActivity(of session: Catalog.Session) -> Date? {
        let use = sessions[session.id]?.lastCacheUse.map { Date(timeIntervalSinceNow: -TimeInterval((.now - $0).components.seconds)) }
        return [session.turnActivity, use].compactMap(\.self).max()
    }

    private let reservationLifetime: Duration
    private var reservation: (token: UUID, expiry: ContinuousClock.Instant)?
    private var mutations = 0
    private var reserved: Bool { reservation.map { $0.expiry > .now } ?? false }
    private var loaded = false
    private var restartingCodex = false
    private let codexRecovery: CodexRecovery?
    var sessions: [String: RuntimeSession] = [:]
    let accountService: @Sendable (Provider) -> (any AccountService)?
    var accounts: [Provider: AccountRecord] = [:]
    /// Errors of turns that failed for lack of a sign-in since the service started, by session. Older errors in a
    /// loaded history stay as they are.
    var explainedFailures: [String: Set<String>] = [:]
    /// Messages of turns without any output that wait for the app to put them back into the prompt field.
    var returnedPrompts: [String: PromptSubmission] = [:]
    /// Busy sessions whose process still uses the account before a switch.
    var reconnectsWhenIdle: Set<String> = []
    // Operation locks span suspension points, including disconnect and replacement of the runtime.
    var sending = Set<String>()
    var transitioning = Set<String>()
    let suspension: any ProcessSuspending
    var pause = SleepPause() {
        didSet { activity.continuation.yield() }
    }
    var endingPause = false
    /// Interrupts of closed Codex sessions that wait for the suspended daemon.
    var closedCodexSessions: [UUID: Task<Void, Never>] = [:]
    /// Why working sessions couldn't be paused, by session, until the Mac wakes.
    var unpaused: [String: String] = [:]
    /// The Codex daemon is about to be suspended.
    var holdsCodexStarts = false
    private var persistenceError: String? {
        didSet {
            if persistenceError != oldValue { activity.continuation.yield() }
        }
    }
    private let legacyReader: @Sendable () async -> [Catalog.Workspace]?
    /// Nil leaves out the facts from the files of the agents.
    private let savedSessions: SavedSessions?

    let peerDirectories: @Sendable () -> [URL]

    package init(peerDirectories: @escaping @Sendable () -> [URL] = { [] }) {
        self.peerDirectories = peerDirectories
        claudeTrust = .current
        terminals = CoreHandoffTerminals()
        savedSessions = SavedSessions()
        reservationLifetime = .seconds(120)
        search = MessageIndex(url: FlockPaths.directory.appending(path: "messages.sqlite"))
        codexRecovery = CodexRecovery(home: CodexHome.defaultURL)
        generateTitle = SessionTitleGenerator.generate
        accountService = \.accountService
        file = RecoveryFile()
        suspension = SignalSuspension(sharedProcesses: { CodexDaemon(codexHome: CodexHome.defaultURL).runningProcesses() })
        legacyReader = {
            let client = HerdrClient(transport: HerdrSocketTransport(requestTimeout: .seconds(3)))
            return try? await Catalog.legacy(client.snapshot())
        }
        factory = {
            switch $0 {
            case .claude: ClaudeRuntime()
            case .codex: CodexRuntime()
            case .antigravity: AntigravityRuntime()
            case .terminal: throw RuntimeError("Terminals are managed by herdr-core")
            }
        }
    }

    init(file: RecoveryFile<Catalog>, reservationLifetime: Duration = .seconds(120),
         legacyReader: @escaping @Sendable () async -> [Catalog.Workspace]? = { [] },
         generateTitle: @escaping @Sendable (String) async throws -> String? = { _ in nil },
         accountService: @escaping @Sendable (Provider) -> (any AccountService)? = { _ in nil },
         search: MessageIndex = MessageIndex(url: nil), savedSessions: SavedSessions? = nil,
         claudeTrust: ClaudeTrust? = nil,
         terminals: any HandoffTerminals = CoreHandoffTerminals(),
         suspension: any ProcessSuspending = SignalSuspension(file: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)),
         peerDirectories: @escaping @Sendable () -> [URL] = { [] },
         factory: @escaping @Sendable (Provider) throws -> any AgentRuntime) {
        self.peerDirectories = peerDirectories
        self.claudeTrust = claudeTrust
        self.terminals = terminals
        self.search = search
        self.savedSessions = savedSessions
        self.reservationLifetime = reservationLifetime
        self.generateTitle = generateTitle
        codexRecovery = nil
        self.accountService = accountService
        self.file = file
        self.suspension = suspension
        self.factory = factory
        self.legacyReader = legacyReader
    }

    package func restore() async throws {
        guard !loaded else { return }
        do {
            try await loadCatalog()
        } catch {
            if !loaded { persistenceError = error.localizedDescription }
            throw error
        }
    }

    private func loadCatalog() async throws {
        // Before the catalog, which can fail to load: no process may stay suspended without a service.
        suspension.releaseLeftovers()
        var saved = try file.load() ?? Catalog()
        legacySessions = saved.workspaces.flatMap(\.sessions).filter(\.legacy)
        let migrating = saved.workspaces.contains { !$0.native } || !saved.unavailable.isEmpty
        saved.workspaces.removeAll { !$0.native }
        saved.unavailable = []
        if saved.workspaces.flatMap(\.sessions).contains(where: { $0.archived != true && $0.sessionID != nil }) {
            await refreshOwnership()
            guard !loaded else { return }
        }
        let interrupted = saved.markInterruptedTurns()
        if migrating || interrupted { try file.saveCatalog(saved) }
        persistenceError = nil
        state = saved
        loaded = true
        Task(priority: .background) { [search, saved] in
            await search.backfill(saved)
        }
        for session in state.workspaces.filter(\.native).flatMap(\.sessions)
        where session.archived != true && session.provider != nil && session.handoffTerminalID == nil {
            do { try start(session) }
            catch { applyAgentEvent(.failure(error.localizedDescription), for: session.id) }
        }
    }

    private func save(mirrorOwnership: Bool = false) throws {
        try file.saveCatalog(state, mirrorOwnership: mirrorOwnership)
        persistenceError = nil
    }

    private func transaction(mirrorOwnership: Bool = false, _ change: (inout Catalog) throws -> Void) throws {
        let old = state
        do {
            try change(&state)
            try save(mirrorOwnership: mirrorOwnership)
        } catch {
            state = old
            throw error
        }
    }

    func launchDirectory(_ path: String, provider: Provider) throws -> String {
        guard provider == .claude, let claudeTrust else { return path }
        let folder = try ClaudeFolder(path)
        guard try claudeTrust.contains(folder) else { throw ClaudeTrust.Required(folder: folder) }
        return folder.path
    }

    private func checkedFolders(_ session: Catalog.Session, provider: Provider) throws -> [String] {
        try (session.additionalDirectories ?? []).map { path in
            do { try validate(session.name, directory: path) }
            catch { throw MissingSessionFolder(path: path) }
            return try launchDirectory(path, provider: provider)
        }
    }

    private func checkOwnership(_ id: String, provider: Provider) throws {
        for folder in peerDirectories() {
            let file = RecoveryFile<Catalog>(catalogAt: folder.appending(path: "state.json"))
            let sessions = try file.load()?.openWorkspaces.flatMap(\.openSessions) ?? []
            if sessions.contains(where: { $0.provider == provider.rawValue && $0.sessionID == id }) {
                throw RuntimeError("Session already open in " + folder.lastPathComponent)
            }
        }
    }

    /// `restoring` holds the settings of the previous process, which the new process would otherwise reset to the defaults.
    func start(_ session: Catalog.Session, restoring: [AgentSetting] = []) throws {
        let id = session.id
        guard state.session(id)?.handoffTerminalID == nil, sessions[id]?.connection == nil, let provider = session.provider.flatMap(Provider.init),
              let path = session.directory else { throw RuntimeError("Invalid session or already connected") }
        let directory: String
        let folders: [String]
        if session.pendingClaudeTrust != nil || session.missingFolder != nil {
            try state.update(id) {
                $0.pendingClaudeTrust = nil
                $0.missingFolder = nil
            }
        }
        do {
            directory = try launchDirectory(path, provider: provider)
            folders = try checkedFolders(session, provider: provider)
        } catch {
            if let missing = error as? MissingSessionFolder {
                try state.update(id) { $0.missingFolder = missing.path }
            }
            if let required = error as? ClaudeTrust.Required {
                if !restoring.isEmpty { pendingReloads[id] = (required.folder, restoring) }
                try state.update(id) { $0.pendingClaudeTrust = required.folder }
            }
            applyAgentEvent(.failure(error.localizedDescription), for: id)
            return
        }
        if let ref = session.sessionID, legacySessions.contains(where: {
            $0.legacy && $0.sessionID == ref && $0.provider == session.provider
        }) { throw RuntimeError("Exit the original agent in Herdr, then resume here") }
        if let ref = session.sessionID { try checkOwnership(ref, provider: provider) }
        let runtime = try factory(provider)
        let (stream, events) = AsyncStream<AgentEvent>.makeStream()
        let startup = Task {
            do {
                try await awaitRunning(provider)
                let emit: @Sendable (AgentEvent) -> Void = { event in events.yield(event) }
                if let role = session.agentRole { try await runtime.configureRole(role) }
                if !folders.isEmpty || session.pendingWorktree == true {
                    try await runtime.configureFolders(folders, newWorktree: session.pendingWorktree == true)
                }
                if let settings = restoring.isEmpty ? session.pendingFork : ForkSettings(restoring) {
                    await runtime.prepareFork(settings)
                }
                if session.hasSent == false, let previousID = session.sessionID {
                    try await runtime.startEmpty(directory: directory, previousID: previousID, emit: emit)
                    // Before the first turn the provider may recreate the session without its name.
                    if session.nameSource == .renamed {
                        _ = try await runtime.renameSession(to: session.name)
                    }
                } else {
                    try await runtime.start(directory: directory, resume: session.sessionID, emit: emit)
                }
                if let mode = restoring.first(where: { $0.id == .mode })?.current {
                    _ = try await runtime.perform(.setting(.mode, mode))
                }
            } catch is SignedOutError {
                events.yield(.signedOut)
            } catch {
                events.yield(.failure(error.localizedDescription))
            }
        }
        attach(id, runtime: runtime, stream: stream, events: events, startup: startup)
    }

    private func attach(_ id: String, runtime: any AgentRuntime, stream: AsyncStream<AgentEvent>,
                        events: AsyncStream<AgentEvent>.Continuation, startup: Task<Void, Never>? = nil) {
        let generation = UUID()
        let session = state.session(id)
        let connection = RuntimeSession.Connection(runtime: runtime, generation: generation, events: events, startup: startup)
        sessions[id] = RuntimeSession(connection: connection, historySeen: session?.status == "idle")
        Task { [weak self] in
            for await event in stream { await self?.accept(event, id: id, generation: generation) }
        }
        // A Codex thread can still be loaded with older values; `settingsLoaded` reports when it is not.
        if session?.provider != Provider.codex.rawValue { recordLoadedSettings(id) }
        applyAgentEvent(.status(.connecting), for: id)
    }

    private func recordLoadedSettings(_ id: String) {
        guard let session = state.session(id), let provider = session.provider.flatMap(Provider.init),
              let directory = session.directory else { return }
        try? state.update(id) { $0.loadedSettings = LoadedSettings.current(provider, directory: directory) }
    }

    private func accept(_ event: AgentEvent, id: String, generation: UUID) {
        guard sessions[id]?.connection?.generation == generation else { return }
        if case .outputStarted = event {
            sessions[id]?.withdrawableClientID = nil
            return
        }
        if case .worktreeDirectory(let path) = event {
            guard state.session(id)?.pendingWorktree == true else { return }
            do {
                try state.update(id) {
                    $0.directory = path
                    $0.pendingWorktree = nil
                }
                try save()
            } catch { persistenceError = error.localizedDescription }
            return
        }
        if case .settingsLoaded = event {
            recordLoadedSettings(id)
            do { try save() } catch { persistenceError = error.localizedDescription }
            return
        }
        let shown = markingIdleCompaction(screeningSignIn(event, for: id), for: id)
        let working = sessions[id]?.isWorking == true
        applyAgentEvent(shown, for: id)
        endTurnSeen(id, wasWorking: working)
        endPauseOnceIdle(id)
        returnUnansweredPrompt(id)
        reconnectOnceIdle(id)
        recordEffortChange(for: id)
        switch shown {
        case .conversation(.title), .failure, .signedOut:
            sessions[id]?.titleTask?.cancel()
            sessions[id]?.titleTask = nil
            switch shown {
            case .failure, .signedOut: return
            default: break
            }
        case .conversation(.reset(_, true)):
            if !transitioning.contains(id), let session = state.session(id), session.archived != true,
               let conversation = sessions[id]?.chat.conversation,
               let title = session.restoredPromptTitle(in: conversation) {
                persistGeneratedTitle(title, for: id)
                return
            }
        case .conversation(.upsert): break
        default: return
        }
        if case .conversation(.upsert(let items)) = shown, case .turnEnded = items.last?.content {
            refreshGeneratedTitle(id, generation: generation)
        }
        guard sessions[id]?.titleTask == nil, let session = state.session(id), session.needsTitle,
              let conversation = sessions[id]?.chat.conversation, conversation.title == nil,
              let prompt = SessionTitleGenerator.firstPrompt(in: conversation) else { return }
        sessions[id]?.titleTask = Task(priority: .utility) { [weak self, generateTitle] in
            let result = try? await generateTitle(String(prompt.prefix(960)))
            let title = result.flatMap(SessionTitleGenerator.normalizedTitle) ?? SessionTitleGenerator.fallbackTitle(prompt)
            if let title { await self?.saveTitle(title, for: id, generation: generation) }
        }
    }

    /// The user stopped the turn after sleep, so its end is no news.
    private func endTurnSeen(_ id: String, wasWorking: Bool) {
        guard let session = sessions[id], session.endsSeen else { return }
        if session.isWorking, !wasWorking { sessions[id]?.endsSeen = false }
        guard session.chat.status == "done" else { return }
        do { try setSeen(true, for: id) } catch { persistenceError = error.localizedDescription }
    }

    private func recordEffortChange(for id: String) {
        guard let runtime = sessions[id], let session = state.session(id),
              let setting = runtime.chat.details?.setting(.effort), let value = setting.current else { return }
        let current = SettingChange.Value(id: value, label: setting.displayValue ?? value)
        var changes = session.settingChanges ?? []
        guard let known = runtime.effort, runtime.chat.status != "connecting" else {
            // A change after the last turn is in no provider history. The effort in use replaces `auto` on a restart.
            let recorded = changes.last { $0.setting == .effort }?.to
            sessions[id]?.effort = recorded?.id == "auto" ? current : recorded ?? current
            return
        }
        guard current.id != known.id else { return }
        sessions[id]?.effort = current
        let items = runtime.chat.conversation?.items ?? []
        guard let last = items.last(where: { !$0.isProvisional }) else { return }
        changes.record(SettingChange(
            setting: .effort, label: setting.label, from: known, to: current, afterItemID: last.id,
            promptCount: items.count { if case .userPrompt = $0.content { !$0.isProvisional } else { false } },
            duringTurn: ["working", "blocked"].contains(runtime.chat.status)
        ))
        do {
            try state.update(id) { $0.settingChanges = changes }
            sessions[id]?.chat.revision = UUID()
            try save()
        } catch { persistenceError = error.localizedDescription }
    }

    private func markingIdleCompaction(_ event: AgentEvent, for id: String) -> AgentEvent {
        let items: [ConversationItem]
        guard case .conversation(let update) = event else { return event }
        switch update {
        case .compacting(var progress?):
            guard sessions[id]?.idleBoundary == .running else {
                sessions[id]?.idleBoundary = nil
                return event
            }
            progress.trigger = .auto
            return .conversation(.compacting(progress))
        case .compacting(nil):
            // Both providers clear progress before publishing the boundary. A queued prompt may already
            // have rearmed the timer while the idle compaction was running.
            let idle = sessions[id]?.idleBoundary == .running
            sessions[id]?.idleBoundary = idle ? .awaitingItem : nil
            return event
        case .upsert(let batch), .reset(let batch, _):
            items = batch
        default: return event
        }
        let known = state.session(id)?.idleCompactionIDs ?? []
        var ids = known
        let previous = sessions[id]?.chat.conversation?.items ?? []
        if sessions[id]?.idleBoundary == .awaitingItem {
            sessions[id]?.idleBoundary = nil
            if let boundary = items.last(where: { item in
                guard case .compaction = item.content else { return false }
                return !previous.contains { $0.id == item.id }
            }) {
                ids.insert(boundary.id)
                sessions[id]?.idleTurn?.compacted = true
            }
        }
        if let end = sessions[id]?.idleTurn?.cancelledEnd(in: update, shown: previous) { ids.insert(end) }
        if ids != known {
            do {
                try state.update(id) { $0.idleCompactionIDs = ids }
                try save()
            } catch { persistenceError = error.localizedDescription }
        }
        guard !ids.isEmpty else { return event }
        let marked = items.compactMap { item in
            guard ids.contains(item.id) else { return item }
            guard case let .compaction(summary, _) = item.content else { return nil }
            var item = item
            item.content = .compaction(summary: summary, whileIdle: true)
            return item
        }
        if case .reset(_, let complete) = update { return .conversation(.reset(marked, isComplete: complete)) }
        return .conversation(.upsert(marked))
    }

    private func refreshGeneratedTitle(_ id: String, generation: UUID) {
        guard let session = state.session(id), session.canRefreshTitle,
              let runtime = sessions[id], let conversation = runtime.chat.conversation, conversation.title == nil,
              let end = conversation.items.last?.id, end == runtime.liveTurnEnd,
              let change = SessionTitleGenerator.TopicChange(title: session.name, conversation: conversation,
                                                             timeline: runtime.timeline) else { return }
        sessions[id]?.titleTask?.cancel()
        sessions[id]?.titleTask = Task(priority: .utility) { [weak self, generateTitle] in
            guard let result = try? await generateTitle(change.prompts),
                  let title = SessionTitleGenerator.normalizedTitle(result), change.accepts(title) else { return }
            await self?.saveTitle(title, for: id, generation: generation, end: end)
        }
    }

    private func saveTitle(_ title: String, for id: String, generation: UUID, end: String? = nil) {
        guard sessions[id]?.connection?.generation == generation, !Task.isCancelled,
              let session = state.session(id), session.archived != true, !transitioning.contains(id),
              sessions[id]?.chat.conversation?.title == nil else { return }
        if let end {
            guard session.canRefreshTitle, sessions[id]?.chat.conversation?.items.last?.id == end else { return }
        } else if !session.needsTitle { return }
        persistGeneratedTitle(title, for: id)
    }

    private func persistGeneratedTitle(_ title: String, for id: String) {
        do {
            try state.update(id) {
                $0.name = title
                $0.generatedTitle = title
            }
            sessions[id]?.chat.revision = UUID()
            try save()
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    func applyAgentEvent(_ event: AgentEvent, for id: String) {
        guard let session = state.session(id) else { return }
        // Providers can report idle during restore before replaying the conversation.
        var event = event
        if session.manuallyUnread == true, case .status(.idle) = event { event = .status(.done) }
        sessions[id, default: RuntimeSession()].apply(event, previousStatus: session.status)
        guard let chat = sessions[id]?.chat else { return }
        if case .conversation(let update) = event {
            switch update {
            case .upsert(let items) where items.allSatisfy({ $0.isProvisional || $0.searchText == nil }): break
            case .reset(_, true), .remove, .upsert:
                // Preserve delivery order across the actor hop, including a rewind followed by new turns.
                writes = Task { [writes, search] in
                    await writes?.value
                    await search.record(update, session: id)
                }
            default: break
            }
        }
        if case .details(let details) = event, let context = ReportedContext(details), context != sessions[id]?.context {
            sessions[id]?.context = context
            writes = Task { [writes, search] in
                await writes?.value
                await search.record(context, session: id)
            }
        }
        var identity = session.sessionID
        if case .identity(let value) = event { identity = value }
        var name = session.name
        if case .conversation(.title(let title)) = event, session.nameSource != .local,
           let provider = session.provider.flatMap(Provider.init) {
            let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            name = trimmed.isEmpty ? provider.name : trimmed
        }
        var model = session.modelName
        if case .details(let details) = event, let name = details.setting(.model)?.displayValue, !name.isEmpty {
            model = name
        }
        let turn = turn(of: session, after: event, chat: chat)
        let activity = turn == .running ? turnActivity(of: session) : session.turnActivity
        // Every other change saves the time as well. Only a long turn without one needs a save of its own.
        let isOutdated = activity.map { $0.timeIntervalSince(session.turnActivity ?? .distantPast) >= turnActivityLag } == true
        guard session.status != chat.status || session.sessionID != identity || session.name != name
                || session.turn != turn || session.modelName != model || isOutdated else { return }
        do {
            try state.update(id) {
                if $0.name != name {
                    $0.nameSource = nil
                    $0.generatedTitle = nil
                }
                $0.name = name
                // Background compaction also reports working. Only a prompt or a blocking request supersedes a manual mark.
                if chat.status == "blocked" { $0.manuallyUnread = nil }
                if chat.status == "done", $0.manuallyUnread != true { $0.pendingFork = nil }
                $0.status = chat.status
                if $0.attachmentIDs != nil, $0.turn != nil, turn == nil { $0.attachmentActivity = Date() }
                $0.turn = turn
                if turn != nil { $0.turnActivity = activity }
                $0.modelName = model
                $0.sessionID = identity
            }
            try save()
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    private func turn(of session: Catalog.Session, after event: AgentEvent, chat: FlockUpdate.Chat) -> Catalog.Session.Turn? {
        // The turn ended, and the conversation or the prompt field keeps the message.
        if case .signedOut = event, session.turn == .running { return nil }
        switch session.turn {
        case .interrupted:
            // The agent can outlive the service and finish the turn on its own.
            guard case .conversation = event, let conversation = chat.conversation, conversation.isComplete,
                  case .turnEnded(let end) = conversation.items.last?.content, end.outcome == .completed else { return .interrupted }
            return nil
        case .running, nil:
            switch chat.status {
            case "working", "blocked": return sessions[session.id]?.idleTurn != nil ? session.turn : .running
            case "idle", "done": return nil
            default: return session.turn
            }
        }
    }

    private func dismissInterrupted(_ ids: [String]) throws {
        let ids = ids.filter { state.session($0)?.turn == .interrupted }
        guard !ids.isEmpty else { return }
        try transaction { catalog in
            for id in ids { try catalog.update(id) { $0.turn = nil } }
        }
    }

    static let continuationPrompt = "Your previous turn was interrupted by a restart. Check the current state, then continue."

    package func compactIdleSessions(using policy: IdleCompaction, lifetime: PromptCacheLifetime, power: any SystemPower,
                                     now: ContinuousClock.Instant = .now) async {
        guard !reserved else { return }
        await withTaskGroup(of: Void.self) { group in
            for (id, session) in sessions where session.compactionArmed {
                group.addTask { await self.compactIfDue(id, policy: policy, lifetime: lifetime, power: power, now: now) }
            }
        }
    }

    /// Cancels the running idle compactions. Returns after their end, or once the calling task is cancelled.
    package func cancelIdleCompactions() async {
        await withTaskGroup(of: Void.self) { group in
            for (id, session) in sessions where session.idleTurn?.isRunning == true {
                group.addTask { await self.cancelIdleCompaction(id) }
            }
        }
    }

    private func cancelIdleCompaction(_ id: String) async {
        guard let connection = sessions[id]?.connection else { return }
        sessions[id]?.idleTurn?.cancelled = true
        // An interrupt has no effect until the agent reports the turn, which can be after it accepted the request.
        var failures = 0
        while sessions[id]?.connection?.generation == connection.generation, sessions[id]?.idleTurn?.isRunning == true {
            do { try await connection.runtime.interrupt() }
            catch {
                guard !Task.isCancelled else { return }
                failures += 1
                if failures == 1 {
                    FileHandle.standardError.write(Data(
                        "flockd: couldn't cancel idle compaction of \(id): \(error.localizedDescription)\n".utf8
                    ))
                }
                guard failures < 10 else { return }
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        guard sessions[id]?.connection?.generation == connection.generation,
              let turn = sessions[id]?.idleTurn, turn.phase == .ended, !turn.compacted else { return }
        // After a short sleep the compaction can still be worth its cost. The cutoff applies as before.
        sessions[id]?.compactionArmed = true
    }

    private func compactIfDue(_ id: String, policy: IdleCompaction, lifetime: PromptCacheLifetime, power: any SystemPower,
                              now: ContinuousClock.Instant) async {
        guard !reserved, let session = sessions[id], session.compactionArmed, session.chat.idleForCompaction,
              let since = session.lastAgentOutput, let generation = session.connection?.generation,
              let provider = state.session(id)?.provider.flatMap(Provider.init) else { return }
        let deadline = since + lifetime.duration(for: provider)
        guard now <= deadline else {
            sessions[id]?.compactionArmed = false
            return
        }
        guard policy.reached(session.chat.details), now - since >= .seconds(policy.minutes * 60),
              provider.capabilities.contains(.compaction), accounts[provider]?.state.isBlocked != true,
              let runtime = try? connected(id), power.isFullyAwake,
              sending.insert(id).inserted else { return }
        sessions[id]?.beginIdleCompaction()
        defer { sending.remove(id) }
        do {
            let started = try await runtime.requestIdleCompaction(by: deadline)
            guard sessions[id]?.connection?.generation == generation else { return }
            if started { endUnstartedIdleTurn(id) } else { sessions[id]?.clearIdleCompaction() }
        } catch {
            guard sessions[id]?.connection?.generation == generation else { return }
            let cancelled = sessions[id]?.idleTurn?.cancelled == true
            sessions[id]?.clearIdleCompaction()
            guard !cancelled else { return }
            let notice = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: .notice(.init(
                kind: .apiError, text: "Couldn't compact while idle: " + error.localizedDescription
            )))
            applyAgentEvent(.conversation(.upsert([notice])), for: id)
        }
    }

    /// An agent can accept a compaction and never report a turn, for example with nothing to compact.
    private func endUnstartedIdleTurn(_ id: String) {
        guard let turn = sessions[id]?.idleTurn, turn.phase == .requested else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            guard let current = sessions[id]?.idleTurn, current.id == turn.id, current.phase == .requested else { return }
            sessions[id]?.idleTurn?.phase = .ended
        }
    }

    private var legacySessions: [Catalog.Session] = []

    @discardableResult
    private func refreshOwnership() async -> Bool {
        guard let spaces = await legacyReader() else { return false }
        legacySessions = spaces.flatMap(\.sessions)
        return true
    }

    private func discover() async -> Catalog {
        var result = Catalog()
        result.refresh("Herdr", with: await legacyReader())
        let existing = state.workspaces.flatMap(\.sessions)
        let owned = Set(existing.map(\.terminalID))
        let handoffs = Set(existing.compactMap(\.handoffTerminalID))
        let live: [Catalog.Workspace]
        do { live = try terminals.live(in: Catalog.Session.endpoints) }
        catch {
            result.unavailable.append("Core (\(error.localizedDescription))")
            return result
        }
        let terminals = live.compactMap { workspace -> Catalog.Workspace? in
            var result = workspace
            result.sessions.removeAll { owned.contains($0.terminalID) || handoffs.contains($0.name) }
            return result.sessions.isEmpty ? nil : result
        }
        result.refresh("Core", with: terminals)
        return result
    }

    // Only the catalog sent to the app carries diagnostics. Recovery snapshots store ownership alone.
    private var handoffSettings: [String: [AgentSetting]] = [:]
    private var handoffWarnings: [String: String] = [:]
    private var reportedCatalog: Catalog {
        var result = state
        // No cleanup date while an apparently idle chat is sending, forking, or waiting on background work.
        for workspace in state.workspaces {
            for session in workspace.sessions where session.attachmentIDs != nil && !session.protectsAttachments {
                let id = session.id
                let runtime = sessions[id]
                if transitioning.contains(id) || sending.contains(id) || runtime?.isWorking == true
                    || runtime?.chat.conversation?.queuedPrompts.isEmpty == false || returnedPrompts[id] != nil {
                    try? result.update(id) { $0.attachmentActivity = nil }
                }
            }
        }
        let folders = sessions.compactMapValues { $0.chat.details?.currentDirectory }
        if !folders.isEmpty { result.sessionFolders = folders }
        if !handoffWarnings.isEmpty { result.handoffWarnings = handoffWarnings }
        let resting = sessions.compactMapValues(\.restingStatus)
        if !resting.isEmpty { result.restingStatuses = resting }
        return reportingPause(result)
    }

    private func refreshTerminals() throws {
        let all = state.workspaces.flatMap(\.sessions)
        let handoffs = all.filter { $0.handoffTerminalID != nil }
        let current = Catalog.Session.endpoints
        var groups = Dictionary(grouping: handoffs, by: { $0.terminalEnvironment ?? current })
        if all.contains(where: { $0.provider == nil }), groups[current] == nil { groups[current] = [] }
        for (endpoints, active) in groups {
            let entries: [CoreTerminals.Terminal]
            do { entries = try terminals.list(in: endpoints, includingFinished: !active.isEmpty).terminals }
            catch {
                for session in active {
                    handoffWarnings[session.id] = "\(session.name): Couldn’t check the CLI. Flock will retry. \(error.localizedDescription)"
                }
                continue
            }
            let live = entries.filter { $0.state != "finished" }
            if endpoints == current { try refreshTerminals(live: Set(live.map(\.address))) }
            let names = Set(live.compactMap(\.name))
            for session in active {
                guard let name = session.handoffTerminalID, !transitioning.contains(session.id) else { continue }
                handoffWarnings[session.id] = nil
                guard !names.contains(name) else { continue }
                // A failed resume can exit before the app even attaches. Read only the exit status.
                let finished = entries.first { $0.state == "finished" && $0.name == name }
                let settings = finished?.exitCode == 0 ? [] : handoffSettings[session.id] ?? []
                try reclaim(session.id, restoring: settings)
                guard let terminal = finished else { continue }
                var failures: [String] = []
                if let code = terminal.exitCode {
                    if code != 0 { failures.append("CLI exited with status \(code).") }
                } else {
                    failures.append("CLI stopped: \(terminal.reason ?? "unknown exit status").")
                }
                do { try terminals.removeFinished(terminal.address, in: endpoints) }
                catch { failures.append("Couldn’t remove the finished terminal: \(error.localizedDescription)") }
                if !failures.isEmpty { handoffWarnings[session.id] = "\(session.name): " + failures.joined(separator: " ") }
            }
        }
    }

    func refreshTerminals(live: Set<String>) throws {
        var updated = state
        guard updated.refreshTerminalStatuses(live: live) else { return try savePendingChanges() }
        try transaction { $0 = updated }
    }

    private func archive(_ sessions: [Catalog.Session], closing workspace: String? = nil) async throws {
        guard sessions.allSatisfy({ $0.handoffTerminalID == nil }) else {
            throw RuntimeError("Exit the native CLI before archiving")
        }
        let ids = Set(sessions.map(\.id))
        guard transitioning.isDisjoint(with: ids), sending.isDisjoint(with: ids),
              sessions.allSatisfy({ !["connecting", "working", "blocked"].contains($0.status) }) else {
            throw RuntimeError("Wait for active sessions to finish before archiving")
        }
        transitioning.formUnion(ids)
        defer { transitioning.subtract(ids) }
        try transaction { catalog in
            if let workspace, let index = catalog.workspaces.firstIndex(where: { $0.id == workspace }) {
                catalog.workspaces[index].closed = true
            }
            // Reopen Last Archived Session sorts by timestamp, even when several rows share a clock tick.
            var timestamp = Date().timeIntervalSinceReferenceDate
            for session in sessions {
                try catalog.update(session.id) {
                    $0.archived = true
                    $0.archivedAt = Date(timeIntervalSinceReferenceDate: timestamp)
                }
                timestamp = timestamp.nextUp
            }
        }
        for id in ids { await disconnect(id) }
    }

    private func reorder<T: Identifiable>(_ items: inout [T], id: String, index: Int,
                                          visible: (T) -> Bool) throws where T.ID == String {
        let positions = items.indices.filter { visible(items[$0]) }
        var ordered = positions.map { items[$0] }
        guard let from = ordered.firstIndex(where: { $0.id == id }), (0...ordered.count).contains(index) else {
            throw RuntimeError("Invalid move")
        }
        let item = ordered.remove(at: from)
        ordered.insert(item, at: index > from ? index - 1 : index)
        for (position, value) in zip(positions, ordered) { items[position] = value }
    }

    private func validate(_ name: String, directory: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RuntimeError("Enter a name")
        }
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw RuntimeError("Directory not found: \(directory)") }
    }

    private func openWorkspace(_ directory: String, name: String? = nil) throws -> String {
        if let index = try state.workspaceIndex(for: directory) {
            if state.workspaces[index].closed == true {
                try transaction { $0.workspaces[index].closed = false }
            }
            return state.workspaces[index].id
        }
        let folder = URL(filePath: directory).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name ?? (folder.isEmpty ? "Workspace" : folder)
        try validate(title, directory: directory)
        let id = "Flock/" + UUID().uuidString
        let index = name == nil ? state.workspaces.endIndex : 0
        try transaction { $0.workspaces.insert(.init(id: id, name: title, sessions: [], directory: directory), at: index) }
        return id
    }

    private func create(workspace: String, name: String, provider: Provider, directory: String,
                        resume: String?, staged: Bool = false, additionalDirectories: [String] = [],
                        newWorktree: Bool = false, agentRole: String? = nil) throws -> String {
        try validate(name, directory: directory)
        if let agentRole {
            guard resume == nil, SessionRole(provider: provider, name: agentRole) != nil else {
                throw RuntimeError("Invalid agent role for this session")
            }
        }
        guard !newWorktree || (provider == .claude && resume == nil),
              additionalDirectories.isEmpty || (provider != .terminal && resume == nil) else {
            throw RuntimeError("Folder options require a compatible new session")
        }
        var folders = [String]()
        if !additionalDirectories.isEmpty {
            var seen = Set<String>()
            if !newWorktree { seen.insert(try ClaudeFolder(directory).path) }
            for path in additionalDirectories {
                let resolved = try ClaudeFolder(path).path
                if seen.insert(resolved).inserted { folders.append(resolved) }
            }
        }
        guard let index = state.workspaces.firstIndex(where: { $0.id == workspace && $0.native && $0.closed != true }) else {
            throw RuntimeError("Select a Flock workspace")
        }
        if let resume {
            guard !resume.isEmpty, !resume.hasPrefix("-"), provider != .terminal else {
                throw RuntimeError("Invalid session ID")
            }
            try checkOwnership(resume, provider: provider)
            for existing in state.workspaces.flatMap(\.sessions) + legacySessions
            where existing.provider == provider.rawValue && existing.sessionID == resume {
                if existing.native { throw RuntimeError("Session already in Flock: \(existing.name)") }
                if !staged { throw RuntimeError("Save the session from Herdr first") }
            }
        }
        let id = "Flock/" + UUID().uuidString
        let shell = provider == .terminal
        let terminal = shell ? try CoreTerminals.start(directory: directory, sessionID: id) : ""
        let session = Catalog.Session(
            id: id, name: name, directory: directory, additionalDirectories: folders.isEmpty ? nil : folders,
            pendingWorktree: newWorktree ? true : nil, agentRole: agentRole, provider: shell ? nil : provider.rawValue,
            sessionID: resume, terminalID: terminal, status: staged ? "saved" : (shell ? "live" : "connecting"),
            terminalEnvironment: shell ? Catalog.Session.endpoints : nil, archived: staged, hasSent: resume != nil,
            startedAt: resume == nil ? Date() : nil, archivedAt: staged ? Date() : nil
        )
        try transaction { $0.workspaces[index].sessions.append(session) }
        if !shell && !staged { try start(session) }
        return id
    }

    private func fork(_ id: String, beforePrompt target: String?) async throws -> String {
        let original = try connected(id)
        guard let source = state.session(id), let provider = source.provider.flatMap(Provider.init),
              let directory = source.directory, let ref = source.sessionID, source.hasSent != false,
              ["idle", "done"].contains(source.status), !sending.contains(id),
              transitioning.insert(id).inserted else {
            throw RuntimeError("Wait for the conversation to finish before forking")
        }
        defer { transitioning.remove(id) }
        if let target, sessions[id]?.chat.conversation?.items.contains(where: { item in
            if case .userPrompt = item.content { return item.id == target && !item.isProvisional }
            return false
        }) != true { throw RuntimeError("Prompt no longer available") }
        // Claude can acknowledge a rewind before flushing the new branch to disk.
        let rewind = await original.pendingRewind
        let request = SessionFork(sessionID: ref, beforePrompt: target ?? rewind)
        try validate(source.name, directory: directory)
        let runtime = try factory(provider)
        let (stream, events) = AsyncStream<AgentEvent>.makeStream()
        // Buffer startup events until the provider confirms a distinct, resumable session.
        do {
            let settings = ForkSettings(sessions[id]?.chat.details?.settings ?? [])
            await runtime.prepareFork(settings)
            let path = try launchDirectory(directory, provider: provider)
            if let role = source.agentRole { try await runtime.configureRole(role) }
            let folders = try checkedFolders(source, provider: provider)
            if !folders.isEmpty { try await runtime.configureFolders(folders, newWorktree: false) }
            let result = try await runtime.startFork(directory: path, fork: request) { events.yield($0) }
            let child = result.id
            guard !child.isEmpty, !child.hasPrefix("-"), child != ref,
                  !(state.workspaces.flatMap(\.sessions) + legacySessions).contains(where: {
                      $0.provider == source.provider && $0.sessionID == child
                  }) else { throw RuntimeError("The agent didn’t return a new session ID") }
            let inheritedImages = result.hasHistory ? source.attachmentIDs : nil
            let copy = Catalog.Session(
                id: "Flock/" + UUID().uuidString, name: "Fork of " + source.name, directory: directory,
                additionalDirectories: source.additionalDirectories, agentRole: source.agentRole,
                provider: source.provider, sessionID: child, terminalID: "", status: "connecting",
                archived: false, hasSent: result.hasHistory,
                pendingFork: provider == .claude || !result.hasHistory ? settings : nil,
                idleCompactionIDs: source.idleCompactionIDs, nameSource: .local,
                startedAt: Date(), attachmentIDs: inheritedImages,
                attachmentActivity: inheritedImages == nil ? nil : Date()
            )
            try transaction(mirrorOwnership: inheritedImages != nil) { catalog in
                guard let index = catalog.workspaces.firstIndex(where: {
                    $0.native && $0.closed != true && $0.sessions.contains { $0.id == id }
                }), let position = catalog.workspaces[index].sessions.firstIndex(where: { $0.id == id }) else {
                    throw RuntimeError("Source workspace unavailable")
                }
                catalog.workspaces[index].sessions.insert(copy, at: position + 1)
            }
            attach(copy.id, runtime: runtime, stream: stream, events: events)
            return copy.id
        } catch {
            events.finish()
            await runtime.stop()
            throw error
        }
    }

    private func handoff(_ id: String) async throws {
        let runtime = try connected(id)
        guard let session = state.session(id), session.canHandoff, let resume = session.cliResume,
              !sending.contains(id), transitioning.insert(id).inserted else {
            throw RuntimeError("Wait for a saved, idle conversation before switching to the CLI")
        }
        defer { transitioning.remove(id) }
        guard await runtime.pendingRewind == nil else {
            throw RuntimeError("Send a message before switching to the CLI: the rewind isn’t saved yet")
        }
        _ = try checkedFolders(session, provider: resume.provider)
        try terminals.validate(resume)
        try await runtime.validateHandoff()
        guard state.session(id)?.canHandoff == true, state.session(id)?.sessionID == resume.sessionID else {
            throw RuntimeError("Session changed while switching to the CLI")
        }
        guard let chat = sessions[id]?.chat, chat.requests.isEmpty, chat.cards?.isEmpty != false,
              chat.conversation?.queuedPrompts.isEmpty != false,
              chat.conversation?.subagents.allSatisfy(\.isFinished) != false,
              chat.conversation?.backgroundShells.contains(where: \.isRunning) != true else {
            throw RuntimeError("Resolve requests, queued messages, subagents, and background commands before switching to the CLI")
        }
        let name = "flock-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(26)
        let settings = chat.details?.settings ?? []
        await disconnect(id, awaitingExit: true)
        do {
            try transaction(mirrorOwnership: true) { catalog in
                try catalog.update(id) {
                    $0.handoffTerminalID = name
                    $0.terminalEnvironment = Catalog.Session.endpoints
                    $0.status = "live"
                }
            }
        } catch {
            restartChat(id, restoring: settings)
            await sessions[id]?.connection?.startup?.value
            throw error
        }
        handoffSettings[id] = settings
        handoffWarnings[id] = nil
        do {
            try terminals.launch(resume, name: name)
        } catch {
            // A timeout may mean the CLI started but the reply was lost.
            if let live = try? terminals.live(in: Catalog.Session.endpoints),
               !live.flatMap(\.sessions).contains(where: { $0.name == name }) {
                try reclaim(id, restoring: settings)
                await sessions[id]?.connection?.startup?.value
            }
            throw error
        }
    }

    private func reclaim(_ id: String, restoring settings: [AgentSetting]) throws {
        try transaction { catalog in
            try catalog.update(id) {
                $0.handoffTerminalID = nil
                if $0.attachmentIDs != nil { $0.attachmentActivity = Date() }
                $0.terminalEnvironment = nil
                $0.status = "connecting"
            }
        }
        handoffSettings[id] = nil
        restartChat(id, restoring: settings)
        // Polling must not block other chats while the original permission mode is restored.
        if !settings.isEmpty, let startup = sessions[id]?.connection?.startup, transitioning.insert(id).inserted {
            Task {
                await startup.value
                transitioning.remove(id)
            }
        }
    }

    private func restartChat(_ id: String, restoring settings: [AgentSetting]) {
        guard let session = state.session(id) else { return }
        do { try start(session, restoring: settings) }
        catch { applyAgentEvent(.failure(error.localizedDescription), for: id) }
    }

    private func reload(_ id: String) async throws {
        let runtime = try connected(id)
        guard let session = state.session(id), session.native,
              session.provider.flatMap(Provider.init)?.canReload == true else {
            throw RuntimeError("This agent doesn’t support reloading")
        }
        guard ["idle", "done"].contains(session.status), !sending.contains(id),
              transitioning.insert(id).inserted else {
            throw RuntimeError("Wait for the session to finish before reloading")
        }
        // Held until the settings are restored: a prompt sent earlier would run in the default permission mode.
        defer { transitioning.remove(id) }
        let conversation = sessions[id]?.chat.conversation
        guard conversation?.subagents.allSatisfy(\.isFinished) != false,
              conversation?.backgroundShells.contains(where: \.isRunning) != true else {
            throw RuntimeError("Stop the running subagents and background commands before reloading")
        }
        // Claude saves a rewind only with the next message.
        guard await runtime.pendingRewind == nil else {
            throw RuntimeError("Send a message before reloading: the rewind isn’t saved yet")
        }
        var settings = sessions[id]?.chat.details?.settings ?? []
        // Without a message there is no thread to keep: the start creates another one.
        if session.provider == Provider.codex.rawValue, session.hasSent != false {
            try await runtime.unload()
            settings = []
        }
        await disconnect(id, awaitingExit: true)
        guard let current = state.session(id) else { throw RuntimeError("Session not found") }
        try start(current, restoring: settings)
        await sessions[id]?.connection?.startup?.value
    }

    func disconnect(_ id: String, awaitingExit: Bool = false) async {
        guard let connection = sessions[id]?.connection else { return }
        sessions[id]?.connection = nil
        connection.events.finish()
        connection.startup?.cancel()
        sessions[id]?.titleTask?.cancel()
        if await endPause(ofClosed: id, runtime: connection.runtime) {
            // The runtime stops with the interrupt.
        } else if awaitingExit { await connection.runtime.close() } else { await connection.runtime.stop() }
        sessions[id] = nil
    }

    func connected(_ id: String) throws -> any AgentRuntime {
        guard state.session(id)?.archived != true, !transitioning.contains(id), let session = sessions[id],
              let connection = session.connection, session.chat.status != "connecting", session.chat.status != "disconnected" else { throw RuntimeError("Session isn’t connected") }
        if isSuspended(id), let provider = provider(of: id) { throw SessionPausedError(provider: provider) }
        return connection.runtime
    }

    private func regenerateTitle(_ id: String) async throws {
        _ = try connected(id)
        guard let session = state.session(id), let generation = sessions[id]?.connection?.generation,
              let conversation = sessions[id]?.chat.conversation, conversation.isComplete else {
            throw RuntimeError("Wait for the conversation to load")
        }
        guard let excerpt = SessionTitleGenerator.conversationExcerpt(conversation) else {
            throw RuntimeError("Send a message before generating a title")
        }
        // Leave time for the provider rename before the client stops waiting for the service.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        guard let result = try await generateTitle(excerpt), let title = SessionTitleGenerator.normalizedTitle(result) else {
            throw RuntimeError("Couldn't generate a title: the on-device model returned no result")
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw RuntimeError("Title generation timed out") }
        guard sessions[id]?.connection?.generation == generation, state.session(id)?.name == session.name else {
            throw RuntimeError("Couldn't apply the title: the session changed during generation")
        }
        try await editSession(id, name: title, notes: nil)
    }

    private func editSession(_ id: String, name: String?, notes: String?) async throws {
        guard let session = state.session(id) else { throw RuntimeError("Session not found") }
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title?.isEmpty != true else { throw RuntimeError("Enter a name") }
        var source: Catalog.Session.NameSource?
        if let title, title != session.name, session.provider != nil {
            let runtime = try connected(id)
            sessions[id]?.titleTask?.cancel()
            transitioning.insert(id)
            defer { transitioning.remove(id) }
            source = try await runtime.renameSession(to: title) ? .renamed : .local
        }
        try transaction { catalog in
            try catalog.update(id) {
                if let title, title != session.name {
                    $0.name = title
                    $0.nameSource = source
                    $0.generatedTitle = nil
                }
                if let notes { $0.notes = notes.isEmpty ? nil : notes }
            }
        }
        sessions[id]?.chat.revision = UUID()
    }

    private func importLegacy(_ previous: Catalog.Session, into workspace: String) async throws -> String {
        let id = previous.id
        guard await refreshOwnership(),
              let session = legacySessions.first(where: { $0.id == id }), session.legacy,
              session.provider == previous.provider, session.sessionID == previous.sessionID,
              session.terminalID == previous.terminalID, session.directory == previous.directory,
              let cwd = session.directory else {
            throw RuntimeError("Herdr session unavailable")
        }
        if session.provider == nil {
            return try create(workspace: workspace, name: session.name, provider: .terminal, directory: cwd, resume: nil)
        }
        guard let provider = session.provider.flatMap(Provider.init), let ref = session.sessionID else {
            throw RuntimeError("Herdr hasn’t reported a supported session ID")
        }
        return try create(workspace: workspace, name: session.name, provider: provider,
                          directory: cwd, resume: ref, staged: true)
    }

    private func startFresh(replacing id: String) async throws -> String {
        guard let index = state.workspaces.firstIndex(where: { $0.native && $0.closed != true && $0.sessions.contains { $0.id == id } }),
              let position = state.workspaces[index].sessions.firstIndex(where: { $0.id == id }),
              let session = state.session(id), let directory = session.directory,
              let provider = session.provider.flatMap(Provider.init),
              session.archived != true, ["idle", "done"].contains(session.status),
              !transitioning.contains(id), !sending.contains(id) else {
            throw RuntimeError("Wait for the session to finish before starting a new conversation")
        }
        try validate(provider.name, directory: directory)
        let fresh = Catalog.Session(
            id: "Flock/" + UUID().uuidString, name: provider.name, directory: directory,
            additionalDirectories: session.additionalDirectories, agentRole: session.agentRole, provider: session.provider,
            terminalID: "", status: "connecting", archived: false, hasSent: false, startedAt: Date()
        )
        try transaction { catalog in
            try catalog.update(id) {
                $0.archived = true
                $0.archivedAt = Date()
            }
            catalog.workspaces[index].sessions.insert(fresh, at: position)
        }
        try start(fresh)
        transitioning.insert(id)
        defer { transitioning.remove(id) }
        await disconnect(id)
        return fresh.id
    }

    func resume(_ id: String) async throws {
        guard transitioning.insert(id).inserted else { throw RuntimeError("Session is changing state") }
        defer { transitioning.remove(id) }
        if let saved = state.session(id), saved.sessionID != nil {
            let verified = await refreshOwnership()
            if saved.status == "saved", !verified {
                throw RuntimeError("Couldn’t verify whether Herdr released the session. Reconnect to Herdr and retry.")
            }
        }
        guard let session = state.session(id), session.native,
              session.archived == true || session.status == "disconnected" else {
            throw RuntimeError("Session is already open")
        }
        if let ref = session.sessionID, legacySessions.contains(where: {
            $0.legacy && $0.sessionID == ref && $0.provider == session.provider
        }) { throw RuntimeError("Exit the original agent in Herdr, then resume here") }
        await disconnect(id)
        try transaction { catalog in
            try catalog.update(id) {
                // Reconnecting an open session keeps the offer to continue. Reopening an archived one does not.
                if $0.archived == true { $0.turn = nil }
                $0.archived = false
                $0.archivedAt = nil
            }
            if let index = catalog.workspaces.firstIndex(where: { $0.sessions.contains { $0.id == id } }) {
                catalog.workspaces[index].closed = false
            }
        }
        if session.provider != nil {
            if let pending = pendingReloads[id], session.includesClaudeFolder(pending.folder) {
                try start(session, restoring: pending.settings)
                await sessions[id]?.connection?.startup?.value
            } else {
                try start(session)
            }
            if state.session(id)?.pendingClaudeTrust == nil { pendingReloads[id] = nil }
        }
    }

    private func setSeen(_ seen: Bool, for id: String) throws {
        guard let session = state.session(id), session.provider != nil, session.archived != true,
              session.status == (seen ? "done" : "idle") else { return }
        let status = seen ? "idle" : "done"
        try transaction { catalog in
            try catalog.update(id) {
                $0.status = status
                $0.manuallyUnread = seen ? nil : true
            }
        }
        sessions[id]?.setSeen(seen)
        // The mark of the user outlasts late events of the stopped turn.
        if !seen { sessions[id]?.endsSeen = false }
        if seen, let session = sessions[id], let conversation = session.chat.conversation,
           let end = session.timeline.latest(conversation) {
            writes = Task { [writes, search] in
                await writes?.value
                await search.markRead(session: id, end: end)
            }
        }
    }

    private func sessionFacts(only id: String?) async -> SessionFactsReport {
        await search.retryBackfill(state)
        let sessions = state.workspaces.filter(\.native).flatMap(\.sessions).filter {
            $0.native && $0.provider != nil && (id == nil || $0.id == id)
        }
        async let saved = savedSessions?.read(sessions)
        var stats = [String: MessageStats](), contexts = [String: ReportedContext]()
        var indexError: (any Error)?
        do {
            contexts = try await search.contexts()
            stats = try await search.stats()
        } catch { indexError = error }
        let issues = await search.issues()
        let files = await saved ?? [:]
        return SessionFactsReport(facts: Dictionary(uniqueKeysWithValues: sessions.map { session in
            (session.id, SessionFacts(session, stats: stats[session.id], saved: files[session.id], reported: contexts[session.id],
                                      indexIssue: issues[session.id]))
        }), indexError: indexError)
    }

    /// The file of the agent also holds turns from outside Flock. The index covers agents whose files state no messages,
    /// and sessions whose file is gone.
    private func lastExchange(of session: Catalog.Session) async throws -> SessionPreview? {
        do {
            if let saved = try await savedSessions?.lastExchange(session) {
                let preview = SessionPreview(request: saved.request, update: saved.reply)
                // The prompt of a long turn can sit before the part of the file that is read.
                if preview.request == nil, let indexed = try? await search.lastExchange(session.id), indexed.update == preview.update {
                    return indexed
                }
                return preview
            }
        } catch SavedSessionError.missing {
            if let indexed = try await search.lastExchange(session.id) { return indexed }
            guard session.hasSent != false else { return nil }
            throw SavedSessionError.missing
        }
        return try await search.lastExchange(session.id)
    }

    private func serviceUpdate(force: Bool? = nil) throws -> FlockUpdate {
        try savePendingChanges()
        var blockers: [String] = []
        if reserved { blockers.append("Another update is in progress") }
        if mutations > 0 || !sending.isEmpty || !transitioning.isEmpty || restartingCodex {
            blockers.append("A session command is in progress")
        }
        let canReserve = blockers.isEmpty
        for workspace in state.openWorkspaces {
            for session in workspace.openSessions where session.provider != nil {
                let name = "\(workspace.name) / \(session.name)"
                guard let runtime = sessions[session.id], runtime.connection != nil else {
                    blockers.append("\(name): unknown activity")
                    continue
                }
                if let reason = runtime.updateBlocker { blockers.append("\(name): \(reason)") }
            }
        }
        var token: UUID?
        if let force, canReserve, force || blockers.isEmpty {
            let id = UUID()
            reservation = (id, .now + reservationLifetime)
            token = id
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "FlockBackendBuild") as? String ?? ""
        return FlockUpdate(serviceUpdate: ServiceUpdateStatus(build: build, blockers: blockers, reservation: token))
    }

    package func perform(_ command: FlockCommand) async throws -> FlockUpdate {
        do { return try await execute(command) }
        catch let required as SignInRequired { return FlockUpdate(signInRequired: required) }
    }

    private func execute(_ command: FlockCommand) async throws -> FlockUpdate {
        try await restore()
        let mutates = switch command {
        case .updateStatus, .reserveUpdate, .cancelUpdate, .catalog, .chat, .pending, .searchMessages,
             .archivedMessages, .replyPreview: false
        default: true
        }
        // Keep the guard across actor suspension points, including provider RPCs.
        if mutates {
            guard !reserved else { throw RuntimeError("Flock is preparing to update. Try again after the update.") }
            mutations += 1
        }
        defer { if mutates { mutations -= 1 } }
        var selected: String?
        switch command {
        case .updateStatus:
            return try serviceUpdate()
        case let .reserveUpdate(force):
            return try serviceUpdate(force: force)
        case let .cancelUpdate(token):
            if reservation?.token == token { reservation = nil }
            return FlockUpdate()
        case let .launch(terminal, provider, directory):
            guard Provider.agents.contains(provider),
                  let workspace = state.openWorkspaces.first(where: { $0.sessions.contains { $0.id == terminal } }),
                  let shell = state.session(terminal), shell.archived != true, shell.provider == nil else {
                throw RuntimeError("Select an open Flock terminal")
            }
            let cwd = try directory ?? CoreTerminals.foregroundDirectory(shell.terminalID)
            try await requireAccount(provider, in: cwd, starting: true)
            selected = try create(workspace: workspace.id, name: provider.name, provider: provider,
                                  directory: cwd, resume: nil)
        case let .seen(id): try setSeen(true, for: id)
        case let .unseen(id): try setSeen(false, for: id)
        case let .reorder(id, index):
            try transaction { catalog in
                if catalog.openWorkspaces.contains(where: { $0.id == id }) {
                    try reorder(&catalog.workspaces, id: id, index: index) { $0.closed != true }
                } else if let owner = catalog.workspaces.firstIndex(where: { $0.sessions.contains { $0.id == id } }) {
                    try reorder(&catalog.workspaces[owner].sessions, id: id, index: index) { $0.archived != true }
                } else { throw RuntimeError("Workspace or session not found") }
            }
        case .discover:
            return FlockUpdate(catalog: await discover())
        case let .editSession(id, name, notes):
            try await editSession(id, name: name, notes: notes)
        case let .setClosed(id, closed):
            guard let index = state.workspaces.firstIndex(where: { $0.native && $0.id == id }) else {
                throw RuntimeError("Workspace not found")
            }
            if closed {
                try await archive(state.workspaces[index].sessions.filter { $0.archived != true }, closing: id)
            } else {
                try transaction { $0.workspaces[index].closed = false }
            }
        case .catalog:
            if state.workspaces.contains(where: { $0.sessions.contains { $0.handoffTerminalID != nil } }) {
                if !reserved { try refreshTerminals() }
            }
            if let persistenceError { throw RuntimeError(persistenceError) }
        case .workspace(let name, let directory):
            selected = try openWorkspace(directory, name: name)
        case .openWorkspace(let directory):
            selected = try openWorkspace(directory)
        case let .create(workspace, name, provider, directory, resume, folders, newWorktree, agentRole):
            try await requireAccount(provider, in: directory, starting: true)
            if resume != nil { await refreshOwnership() }
            selected = try create(workspace: workspace, name: name, provider: provider, directory: directory,
                                  resume: resume, additionalDirectories: folders, newWorktree: newWorktree, agentRole: agentRole)
        case let .importLegacy(previous, workspace):
            selected = try await importLegacy(previous, into: workspace)
        case let .generateTitle(id):
            try await regenerateTitle(id)
        case let .rename(id, name):
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RuntimeError("Enter a name") }
            if let index = state.workspaces.firstIndex(where: { $0.id == id && $0.native }) {
                try transaction { $0.workspaces[index].name = name }
            } else {
                try await editSession(id, name: name, notes: nil)
            }
        case let .move(id, workspace):
            try transaction { catalog in
                guard let target = catalog.workspaces.firstIndex(where: { $0.id == workspace && $0.native && $0.closed != true }),
                      let item = catalog.session(id), item.native else { throw RuntimeError("Workspace or session not found") }
                for index in catalog.workspaces.indices { catalog.workspaces[index].sessions.removeAll { $0.id == id } }
                catalog.workspaces[target].sessions.append(item)
            }
        case let .fork(id, target):
            try await requireAccount(for: id)
            selected = try await fork(id, beforePrompt: target)
        case .fresh(let id):
            try await requireAccount(for: id)
            selected = try await startFresh(replacing: id)
        case .refreshStatus(let id):
            let runtime = try connected(id)
            guard !sending.contains(id) else { throw RuntimeError("Session is busy") }
            try await runtime.refreshStatus()
        case .handoff(let id):
            try await handoff(id)
        case .reload(let id):
            try await reload(id)
        case .archive(let id):
            guard let session = state.session(id), session.native else { throw RuntimeError("Session not found") }
            try await archive([session])
        case .archiveSessions(let ids):
            let selected = try ids.map { id in
                guard let session = state.session(id), session.native, session.archived != true else {
                    throw RuntimeError("Session unavailable")
                }
                return session
            }
            try await archive(selected)
        case let .reconnectWithDefaultRole(id, role):
            guard let session = state.session(id), session.status == "disconnected", session.archived != true,
                  session.agentRole == role, !transitioning.contains(id) else {
                throw RuntimeError("The session or agent role changed")
            }
            try transaction { catalog in try catalog.update(id) { $0.agentRole = nil } }
            try await resume(id)
        case let .removeMissingFolder(id, path):
            guard let session = state.session(id), session.status == "disconnected", session.archived != true,
                  session.missingFolder == path, session.additionalDirectories?.contains(path) == true else {
                throw RuntimeError("The session folders have changed")
            }
            try transaction { catalog in
                try catalog.update(id) {
                    $0.additionalDirectories?.removeAll { $0 == path }
                    $0.missingFolder = nil
                }
            }
            try await resume(id)
        case let .trustClaudeFolder(id, folder):
            guard let claudeTrust, let session = state.session(id), session.provider == Provider.claude.rawValue,
                  session.archived != true, session.status == "disconnected", session.pendingClaudeTrust == folder,
                  session.includesClaudeFolder(folder) else {
                throw RuntimeError("Folder or session changed. Reconnect to review the folder again.")
            }
            try claudeTrust.grant(folder)
            try await resume(id)
            // One consent covers all open chats waiting on the same folder after a service restart.
            for other in state.openWorkspaces.flatMap(\.openSessions) where other.id != id {
                guard let waiting = state.session(other.id), waiting.pendingClaudeTrust == folder,
                      waiting.archived != true, !transitioning.contains(other.id) else { continue }
                do {
                    if pendingReloads[other.id] == nil { try start(waiting) }
                    else { try await resume(other.id) }
                } catch { applyAgentEvent(.failure(error.localizedDescription), for: other.id) }
            }
        case .resume(let id):
            try await resume(id)
            selected = id
        case .continueInterrupted(let id):
            guard state.session(id)?.turn == .interrupted else { throw RuntimeError("Session is no longer interrupted") }
            try await submit(PromptSubmission(text: Self.continuationPrompt), to: id, immediately: false)
        case .dismissInterrupted(let ids):
            try dismissInterrupted(ids)
        case .endPause(let resumed, let stopped):
            try await endPause(resuming: Set(resumed), stopping: Set(stopped))
        case .cutOffStatuses:
            let ids = state.interruptedSessions.map(\.session.id) + pause.sessions.keys
            return FlockUpdate(statuses: Dictionary(ids.compactMap { id in
                guard let chat = sessions[id]?.chat else { return nil }
                var status = chat.details ?? SessionStatus()
                if let paused = pause.sessions[id] {
                    // A turn cut off mid-way has no recorded end. Its last item is the latest activity.
                    status.idleSince = paused.idleSince ?? status.idleSince
                        ?? chat.conversation?.items.lazy.compactMap(\.timestamp).last
                } else {
                    status.idleSince = sessions[id]?.lastActivity(recorded: state.session(id)?.turnActivity)
                }
                return (id, status)
            }, uniquingKeysWith: { first, _ in first }))
        case .restartCodex(let pid):
            guard let codexRecovery, !restartingCodex else { throw RuntimeError("Codex restart unavailable") }
            guard peerDirectories().isEmpty else { throw RuntimeError("Stop other Flock services before restarting Codex.") }
            try requireRunning(.codex)
            restartingCodex = true
            defer { restartingCodex = false }
            try await codexRecovery.restart(pid: pid)
            return FlockUpdate()
        case .pending(let provider):
            let pending = state.openWorkspaces.flatMap(\.sessions).filter {
                $0.provider == provider.rawValue && $0.archived != true
            }.flatMap { sessions[$0.id]?.chat.pending(session: .init(kind: provider.kind, value: $0.id)) ?? [] }
            var update = FlockUpdate(pending: pending)
            if provider == .codex {
                update.orphanedCodexPID = codexRecovery?.orphanedPID
                update.codexVersionNotice = sessions.values.lazy.compactMap { ($0.connection?.runtime as? CodexRuntime)?.versionNotice }.first
            }
            return update
        case let .searchMessages(query, workspace, limit):
            await writes?.value
            let hits = try await search.hits(query, catalog: state, workspace: workspace, limit: limit)
            return FlockUpdate(hits: hits)
        case .sessionFacts(let id):
            await writes?.value
            return FlockUpdate(facts: await sessionFacts(only: id))
        case .lastExchange(let id):
            guard let session = state.session(id), session.native else { throw RuntimeError("Session not found") }
            await writes?.value
            return FlockUpdate(lastExchange: try await lastExchange(of: session))
        case .archivedMessages(let id):
            guard state.session(id)?.archived == true else { throw RuntimeError("Session is no longer archived") }
            await writes?.value
            return FlockUpdate(items: try await search.items(id))
        case let .activity(id, scope, generate, page):
            await writes?.value
            guard let runtime = sessions[id], let entry = state.session(id), entry.archived != true
            else { throw RuntimeError("Session unavailable") }
            let revision = runtime.chat.revision
            let report = await search.activity(session: id, timeline: runtime.timeline, chat: runtime.chat,
                                               scope: scope, generate: generate, page: page)
            // Inference can outlive a pending approval, a rewind, or the entire session.
            guard let latest = sessions[id], let current = state.session(id), current.archived != true
            else { throw RuntimeError("Session unavailable") }
            if latest.chat.revision != revision {
                let fresh = await search.activity(session: id, timeline: latest.timeline, chat: latest.chat,
                                                  scope: scope, generate: false, page: page)
                return FlockUpdate(activity: fresh)
            }
            return FlockUpdate(activity: report)
        case .replyPreview(let id):
            guard let chat = sessions[id]?.chat, chat.status == "done", let end = sessions[id]?.liveTurnEnd,
                  let conversation = chat.conversation, conversation.items.last?.id == end else { return FlockUpdate() }
            return FlockUpdate(replyPreview: conversation.replyPreview)
        case .chat(let id, let revision, let history):
            guard let runtimeSession = sessions[id], let session = state.session(id), session.archived != true else {
                throw RuntimeError("Session unavailable")
            }
            return runtimeSession.update(for: session, revision: revision, history: history)
        case let .accounts(watching):
            return FlockUpdate(accounts: accountOverview(watching: watching))
        case let .account(provider, action):
            return FlockUpdate(accounts: try await perform(action, on: provider))
        case let .promptReturned(id, clientID, placed):
            await confirmReturn(of: clientID, in: id, placed: placed)
            return FlockUpdate()
        case let .action(id, .sendNow(prompt)):
            try await submit(prompt, to: id, immediately: true)
        // The chat follows a subagent by polling and would give up after an error.
        case .action(let id, .subagent) where isSuspended(id): return FlockUpdate()
        case let .action(id, action):
            let runtime = try connected(id)
            switch action {
            case .respond(let request, _):
                guard sessions[id]?.chat.cards?.contains(where: { $0.id == request }) == true else {
                    throw AgentError.requestGone(id: request)
                }
            case .fileRewindPreview:
                // A dry run may outlive its picker selection. Keep the session available for the next action.
                guard let session = state.session(id), ["idle", "done"].contains(session.status),
                      !sending.contains(id) else { throw RuntimeError("Session is busy") }
            case .rewind, .rewindWithFiles, .shellCommand, .compact:
                guard let session = state.session(id), ["idle", "done"].contains(session.status),
                      sending.insert(id).inserted else { throw RuntimeError("Session is busy") }
                defer { sending.remove(id) }
                sessions[id]?.compactionArmed = false
                sessions[id]?.clearIdleCompaction()
                if session.attachmentIDs != nil {
                    try transaction(mirrorOwnership: true) { catalog in
                        try catalog.update(id) { $0.attachmentActivity = Date() }
                    }
                }
                guard case .shellCommand = action, session.hasSent == false else {
                    return try await runtime.perform(action)
                }
                // A user shell turn alone makes the native thread resumable.
                try transaction { catalog in
                    try catalog.update(id) { $0.hasSent = true }
                }
                do {
                    return try await runtime.perform(action)
                } catch {
                    try transaction { catalog in
                        try catalog.update(id) { $0.hasSent = false }
                    }
                    throw error
                }
            default: break
            }
            return try await runtime.perform(action)
        case .send(let id, let text):
            return try await perform(.submit(session: id, prompt: PromptSubmission(text: text)))
        case .submit(let id, let prompt):
            try await submit(prompt, to: id, immediately: false)
        case .interruptAndWithdraw(let id, let clientID):
            try dismissInterrupted([id])
            return try await interruptAndWithdraw(id, clientID: clientID)
        case .interrupt(let id):
            try await connected(id).interrupt()
            try dismissInterrupted([id])
        case let .answer(id, request, choice):
            guard sessions[id]?.chat.requests.contains(where: { $0.id == request }) == true else {
                throw RuntimeError("Request no longer pending")
            }
            try await connected(id).answer(id: request, choice: choice)
        }
        return FlockUpdate(catalog: reportedCatalog, selected: selected)
    }

    private func interruptAndWithdraw(_ id: String, clientID: String) async throws -> FlockUpdate {
        let runtime = try connected(id)
        guard sessions[id]?.withdrawableClientID == clientID, sessions[id]?.chat.status == "working",
              sending.insert(id).inserted else {
            try await runtime.interrupt()
            return FlockUpdate()
        }
        defer {
            sending.remove(id)
            sessions[id]?.withdrawableClientID = nil
        }
        let generation = sessions[id]?.connection?.generation
        try await runtime.interrupt()

        // Codex publishes idle and the interrupted turn on separate streams. Require both before reverting.
        let deadline = ContinuousClock.now + .seconds(3)
        while sessions[id]?.connection?.generation == generation, sessions[id]?.withdrawableClientID == clientID,
              let chat = sessions[id]?.chat, ContinuousClock.now < deadline {
            switch chat.withdrawal(for: clientID) {
            case .ineligible: return FlockUpdate()
            case .waiting: break
            case .rewind(let promptID):
                _ = try await runtime.perform(.rewind(promptID))
                sessions[id]?.compactionArmed = false
                sessions[id]?.clearIdleCompaction()
                return FlockUpdate(withdrawn: true)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        return FlockUpdate()
    }

    private func submit(_ prompt: PromptSubmission?, to id: String, immediately: Bool) async throws {
        let command = prompt.flatMap { $0.files.isEmpty ? SlashCommand(parsing: $0.text) : nil }
        // Checked before the session: Antigravity disconnects a session without a sign-in.
        if let provider = state.session(id)?.provider.flatMap(Provider.init), command.map(provider.handlesLocally) != true {
            try await requireAccount(for: id)
        }
        let runtime = try connected(id)
        guard let session = state.session(id), let provider = session.provider.flatMap(Provider.init),
              let previousActivity = RuntimeActivity(rawValue: session.status),
              previousActivity == .idle || previousActivity == .done ||
              (previousActivity == .working && !provider.capabilities.isDisjoint(with: [.steer, .queuedPrompts])),
              !immediately || provider.capabilities.contains(.sendNow),
              prompt.map({ !$0.text.isEmpty || !$0.files.isEmpty }) ?? immediately,
              sending.insert(id).inserted else {
            throw RuntimeError("Session is busy or the prompt is empty")
        }
        defer { sending.remove(id) }
        guard let prompt else {
            _ = try await runtime.perform(.sendNow(nil))
            return
        }
        let control = command.map(provider.handlesLocally) == true
        let idleTurn = sessions[id]?.idleTurn
        let seen = sessions[id]?.historySeen == true
        let generation = sessions[id]?.connection?.generation
        // A message sent during a turn proves no request, so the last known use of the prompt cache still counts.
        let startsTurn = session.status != "working" || idleTurn?.isRunning == true
        if !control {
            try transaction(mirrorOwnership: session.attachmentIDs != nil || !prompt.files.isEmpty) { catalog in
                try catalog.update(id) {
                    // A provider can accept a queued prompt even if the reply is lost. Keep the claim on failure.
                    $0.recordAttachments(prompt.files)
                    $0.hasSent = true
                    $0.turn = .running
                    if startsTurn { $0.turnActivity = Date() }
                    $0.manuallyUnread = nil
                }
            }
            // The prompt can join or follow the turn of an idle compaction without an idle status in between.
            sessions[id]?.idleTurn = nil
            sessions[id]?.endsSeen = false
            applyAgentEvent(.status(.working), for: id)
        }
        // Reverting a queued or steered message could also erase the preceding work in the same turn.
        sessions[id]?.withdrawableClientID = session.status != "working" && provider.capabilities.contains(.rewind)
            && !control ? prompt.clientID : nil
        let previousOutput = sessions[id]?.lastAgentOutput
        let previousStart = sessions[id]?.turnStarted
        if !control {
            if startsTurn {
                sessions[id]?.lastAgentOutput = nil
                sessions[id]?.turnStarted = .now
            }
            retryAccount(for: id, with: session.status == "working" ? nil : prompt)
        }
        do {
            if immediately { _ = try await runtime.perform(.sendNow(prompt)) }
            else { try await runtime.submit(prompt) }
            if command?.name == "compact" || command?.name == "rewind" {
                sessions[id]?.compactionArmed = false
                sessions[id]?.clearIdleCompaction()
            } else if !control {
                sessions[id]?.compactionArmed = true
            }
        } catch {
            sessions[id]?.withdrawableClientID = nil
            let answered = sessions[id]?.lastAgentOutput != nil
            if !control, !answered {
                sessions[id]?.lastAgentOutput = previousOutput
                sessions[id]?.turnStarted = previousStart
            }
            if sessions[id]?.unanswered?.clientID == prompt.clientID { sessions[id]?.unanswered = nil }
            let running = state.session(id)?.status == "working"
            if !control, let idleTurn, sessions[id]?.connection?.generation == generation {
                sessions[id]?.restoreIdleTurn(idleTurn, seen: seen)
                // The end of the compaction counted as the end of a turn of the user.
                if state.session(id)?.status == "done", seen { applyAgentEvent(.idleWithHistory, for: id) }
            }
            if !control, running {
                try transaction { catalog in
                    try catalog.update(id) {
                        $0.hasSent = session.hasSent
                        $0.turn = session.turn
                        $0.turnActivity = session.turnActivity
                        $0.manuallyUnread = session.manuallyUnread
                    }
                }
                applyAgentEvent(.status(previousActivity), for: id)
            } else if !control, startsTurn, !answered, state.session(id)?.turn != nil {
                // The agent exited meanwhile, and the turn stays open.
                try transaction { catalog in try catalog.update(id) { $0.turnActivity = session.turnActivity } }
            }
            throw error
        }
    }

    package func snapshot() async throws -> Catalog {
        try await restore()
        if !reserved { try refreshTerminals() }
        return reportedCatalog
    }
}
