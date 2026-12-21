import AgentKit
import CodexKit
import Foundation
import HerdrKit

package actor SessionEngine {
    private let search: MessageIndex
    private var writes: Task<Void, Never>?
    private let file: RecoveryFile<Catalog>
    private let factory: @Sendable (Provider) throws -> any AgentRuntime
    private let generateTitle: @Sendable (String) async -> String?
    private let activity = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var state = Catalog() {
        didSet { activity.continuation.yield() }
    }

    package var activityChanges: AsyncStream<Void> { activity.stream }
    package var menuActivity: MenuActivity { MenuActivity(state, error: persistenceError) }

    package func savePendingChanges() throws {
        // A failed restore leaves an empty in-memory catalog. Never save it over the original.
        if loaded, persistenceError != nil { try save() }
    }

    private let reservationLifetime: Duration
    private var reservation: (token: UUID, expiry: ContinuousClock.Instant)?
    private var mutations = 0
    private var reserved: Bool { reservation.map { $0.expiry > .now } ?? false }
    private var loaded = false
    private var restartingCodex = false
    private let codexRecovery: CodexRecovery?
    private var sessions: [String: RuntimeSession] = [:]
    // Operation locks span suspension points, including disconnect and replacement of the runtime.
    private var sending = Set<String>()
    private var transitioning = Set<String>()
    private var persistenceError: String? {
        didSet {
            if persistenceError != oldValue { activity.continuation.yield() }
        }
    }
    private let legacyReader: @Sendable () async -> [Catalog.Workspace]?

    package init() {
        reservationLifetime = .seconds(120)
        search = MessageIndex(url: FlockPaths.directory.appending(path: "messages.sqlite"))
        codexRecovery = CodexRecovery(home: CodexIntegration.defaultCodexHome)
        generateTitle = SessionTitleGenerator.generate
        file = RecoveryFile(url: FlockPaths.directory.appending(path: "state.json"))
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
         generateTitle: @escaping @Sendable (String) async -> String? = { _ in nil },
         factory: @escaping @Sendable (Provider) throws -> any AgentRuntime) {
        self.reservationLifetime = reservationLifetime
        search = MessageIndex(url: nil)
        self.generateTitle = generateTitle
        codexRecovery = nil
        self.file = file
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
        var saved = try file.load() ?? Catalog()
        legacySessions = saved.workspaces.flatMap(\.sessions).filter(\.legacy)
        let migrating = saved.workspaces.contains { !$0.native } || !saved.unavailable.isEmpty
        saved.workspaces.removeAll { !$0.native }
        saved.unavailable = []
        if saved.workspaces.flatMap(\.sessions).contains(where: { $0.archived != true && $0.sessionID != nil }) {
            await refreshOwnership()
            guard !loaded else { return }
        }
        if migrating { try file.save(saved) }
        persistenceError = nil
        state = saved
        loaded = true
        Task(priority: .background) { [search, saved] in
            await search.backfill(saved)
        }
        for session in state.workspaces.filter(\.native).flatMap(\.sessions)
        where session.archived != true && session.provider != nil {
            do { try start(session) }
            catch { applyAgentEvent(.failure(error.localizedDescription), for: session.id) }
        }
    }

    private func save() throws {
        try file.save(state)
        persistenceError = nil
    }

    private func transaction(_ change: (inout Catalog) throws -> Void) throws {
        let old = state
        do {
            try change(&state)
            try save()
        } catch {
            state = old
            throw error
        }
    }

    private func start(_ session: Catalog.Session) throws {
        let id = session.id
        guard sessions[id]?.connection == nil, let provider = session.provider.flatMap(Provider.init),
              let directory = session.directory else { throw RuntimeError("Invalid session or already connected") }
        if let ref = session.sessionID, legacySessions.contains(where: {
            $0.legacy && $0.sessionID == ref && $0.provider == session.provider
        }) { throw RuntimeError("Exit the original agent in Herdr, then resume here") }
        let runtime = try factory(provider)
        let (stream, events) = AsyncStream<AgentEvent>.makeStream()
        let startup = Task {
            do {
                let emit: @Sendable (AgentEvent) -> Void = { event in events.yield(event) }
                if let settings = session.pendingFork { await runtime.prepareFork(settings) }
                if session.hasSent == false, let previousID = session.sessionID {
                    try await runtime.startEmpty(directory: directory, previousID: previousID, emit: emit)
                    // Before the first turn the provider may recreate the session without its name.
                    if session.nameSource == .renamed {
                        _ = try await runtime.renameSession(to: session.name)
                    }
                } else {
                    try await runtime.start(directory: directory, resume: session.sessionID, emit: emit)
                }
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
        applyAgentEvent(.status(.connecting), for: id)
    }

    private func accept(_ event: AgentEvent, id: String, generation: UUID) {
        guard sessions[id]?.connection?.generation == generation else { return }
        if case .outputStarted = event {
            sessions[id]?.withdrawableClientID = nil
            return
        }
        let event = markingIdleCompaction(event, for: id)
        applyAgentEvent(event, for: id)
        switch event {
        case .conversation(.title), .failure:
            sessions[id]?.titleTask?.cancel()
            sessions[id]?.titleTask = nil
            if case .failure = event { return }
        case .conversation(.reset(_, true)), .conversation(.upsert): break
        default: return
        }
        guard sessions[id]?.titleTask == nil, let session = state.session(id), session.needsTitle,
              let conversation = sessions[id]?.chat.conversation, conversation.title == nil,
              let prompt = SessionTitleGenerator.firstPrompt(in: conversation) else { return }
        sessions[id]?.titleTask = Task(priority: .utility) { [weak self, generateTitle] in
            let result = await generateTitle(prompt)
            let title = result.flatMap(SessionTitleGenerator.shortTitle) ?? SessionTitleGenerator.shortTitle(prompt)
            if let title { await self?.saveTitle(title, for: id, generation: generation) }
        }
    }

    private func markingIdleCompaction(_ event: AgentEvent, for id: String) -> AgentEvent {
        let items: [ConversationItem]
        switch event {
        case .conversation(.compacting(var progress?)):
            guard sessions[id]?.idleBoundary == .running else {
                sessions[id]?.idleBoundary = nil
                return event
            }
            progress.trigger = .auto
            return .conversation(.compacting(progress))
        case .conversation(.compacting(nil)):
            // Both providers clear progress before publishing the boundary. A queued prompt may already
            // have rearmed the timer while the idle compaction was running.
            let idle = sessions[id]?.idleBoundary == .running
            sessions[id]?.idleBoundary = idle ? .awaitingItem : nil
            return event
        case .conversation(.upsert(let batch)), .conversation(.reset(let batch, _)):
            items = batch
        default: return event
        }
        var ids = state.session(id)?.idleCompactionIDs ?? []
        if sessions[id]?.idleBoundary == .awaitingItem {
            sessions[id]?.idleBoundary = nil
            let previous = sessions[id]?.chat.conversation?.items ?? []
            if let boundary = items.last(where: { item in
                guard case .compaction = item.content else { return false }
                return !previous.contains { $0.id == item.id }
            }) {
                ids.insert(boundary.id)
                do {
                    try state.update(id) { $0.idleCompactionIDs = ids }
                    try save()
                } catch { persistenceError = error.localizedDescription }
            }
        }
        guard !ids.isEmpty else { return event }
        var marked = items
        for index in items.indices where ids.contains(items[index].id) {
            if case let .compaction(summary, _) = items[index].content {
                marked[index].content = .compaction(summary: summary, whileIdle: true)
            }
        }
        if case .conversation(.reset(_, let complete)) = event {
            return .conversation(.reset(marked, isComplete: complete))
        }
        return .conversation(.upsert(marked))
    }

    private func saveTitle(_ title: String, for id: String, generation: UUID) {
        guard sessions[id]?.connection?.generation == generation, !Task.isCancelled,
              let session = state.session(id), session.needsTitle,
              sessions[id]?.chat.conversation?.title == nil else { return }
        do {
            try state.update(id) { $0.name = title }
            sessions[id]?.chat.revision = UUID()
            try save()
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    private func applyAgentEvent(_ event: AgentEvent, for id: String) {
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
        var identity = session.sessionID
        if case .identity(let value) = event { identity = value }
        var name = session.name
        if case .conversation(.title(let title)) = event, session.nameSource != .local,
           let provider = session.provider.flatMap(Provider.init) {
            let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            name = trimmed.isEmpty ? provider.name : trimmed
        }
        guard session.status != chat.status || session.sessionID != identity || session.name != name else { return }
        do {
            try state.update(id) {
                if $0.name != name { $0.nameSource = nil }
                $0.name = name
                // Background compaction also reports working. Only a prompt or a blocking request supersedes a manual mark.
                if chat.status == "blocked" { $0.manuallyUnread = nil }
                if chat.status == "done", $0.manuallyUnread != true { $0.pendingFork = nil }
                $0.status = chat.status
                $0.sessionID = identity
            }
            try save()
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    package func compactIdleSessions(using policy: IdleCompaction, now: ContinuousClock.Instant = .now) async {
        guard !reserved, policy.enabled else { return }
        await withTaskGroup(of: Void.self) { group in
            for (id, session) in sessions where session.compactionArmed {
                group.addTask { await self.compactIfDue(id, policy: policy, now: now) }
            }
        }
    }

    private func compactIfDue(_ id: String, policy: IdleCompaction, now: ContinuousClock.Instant) async {
        guard !reserved, let session = sessions[id], session.compactionArmed, let since = session.idleSince,
              let generation = session.connection?.generation,
              policy.reached(session.chat.details), now - since >= .seconds(policy.minutes * 60),
              let provider = state.session(id)?.provider.flatMap(Provider.init),
              provider.capabilities.contains(.compaction), let runtime = try? connected(id),
              sending.insert(id).inserted else { return }
        sessions[id]?.compactionArmed = false
        sessions[id]?.idleBoundary = .running
        defer { sending.remove(id) }
        do {
            let started = try await runtime.requestIdleCompaction()
            if !started, sessions[id]?.connection?.generation == generation {
                sessions[id]?.idleBoundary = nil
            }
        } catch {
            guard sessions[id]?.connection?.generation == generation else { return }
            sessions[id]?.idleBoundary = nil
            let notice = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: .notice(.init(
                kind: .apiError, text: "Couldn't compact while idle: " + error.localizedDescription
            )))
            applyAgentEvent(.conversation(.upsert([notice])), for: id)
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
        let owned = Set(state.workspaces.flatMap(\.sessions).map(\.terminalID))
        let live: [Catalog.Workspace]
        do { live = try CoreTerminals.live() }
        catch {
            result.unavailable.append("Core (\(error.localizedDescription))")
            return result
        }
        let terminals = live.compactMap { workspace -> Catalog.Workspace? in
            var result = workspace
            result.sessions.removeAll { owned.contains($0.terminalID) }
            return result.sessions.isEmpty ? nil : result
        }
        result.refresh("Core", with: terminals)
        return result
    }

    private func refreshTerminals() throws {
        guard state.workspaces.contains(where: { $0.sessions.contains { $0.provider == nil } }),
              let live = try? Set(CoreTerminals.live().flatMap(\.sessions).map(\.terminalID)) else { return }
        try refreshTerminals(live: live)
    }

    func refreshTerminals(live: Set<String>) throws {
        var updated = state
        guard updated.refreshTerminalStatuses(live: live) else { return try savePendingChanges() }
        try transaction { $0 = updated }
    }

    private func archive(_ sessions: [Catalog.Session], closing workspace: String? = nil) async throws {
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
            for id in ids {
                try catalog.update(id) {
                    $0.archived = true
                    $0.archivedAt = Date()
                }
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
                        resume: String?, staged: Bool = false) throws -> String {
        try validate(name, directory: directory)
        guard let index = state.workspaces.firstIndex(where: { $0.id == workspace && $0.native && $0.closed != true }) else {
            throw RuntimeError("Select a Flock workspace")
        }
        if let resume {
            guard !resume.isEmpty, !resume.hasPrefix("-"), provider != .terminal else {
                throw RuntimeError("Invalid session ID")
            }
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
            id: id, name: name, directory: directory, provider: shell ? nil : provider.rawValue,
            sessionID: resume, terminalID: terminal, status: staged ? "saved" : (shell ? "live" : "connecting"),
            terminalEnvironment: shell ? Catalog.Session.endpoints : nil, archived: staged, hasSent: resume != nil,
            archivedAt: staged ? Date() : nil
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
            let result = try await runtime.startFork(directory: directory, fork: request) { events.yield($0) }
            let child = result.id
            guard !child.isEmpty, !child.hasPrefix("-"), child != ref,
                  !(state.workspaces.flatMap(\.sessions) + legacySessions).contains(where: {
                      $0.provider == source.provider && $0.sessionID == child
                  }) else { throw RuntimeError("The agent didn’t return a new session ID") }
            let copy = Catalog.Session(
                id: "Flock/" + UUID().uuidString, name: "Fork of " + source.name, directory: directory,
                provider: source.provider, sessionID: child, terminalID: "", status: "connecting",
                archived: false, hasSent: result.hasHistory,
                pendingFork: provider == .claude || !result.hasHistory ? settings : nil, nameSource: .local
            )
            try transaction { catalog in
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

    private func disconnect(_ id: String) async {
        guard let connection = sessions[id]?.connection else { return }
        sessions[id]?.connection = nil
        connection.events.finish()
        connection.startup?.cancel()
        sessions[id]?.titleTask?.cancel()
        await connection.runtime.stop()
        sessions[id] = nil
    }

    private func connected(_ id: String) throws -> any AgentRuntime {
        guard state.session(id)?.archived != true, !transitioning.contains(id), let session = sessions[id],
              let connection = session.connection, session.chat.status != "connecting", session.chat.status != "disconnected" else { throw RuntimeError("Session isn’t connected") }
        return connection.runtime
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
            id: "Flock/" + UUID().uuidString, name: provider.name, directory: directory, provider: session.provider,
            terminalID: "", status: "connecting", archived: false, hasSent: false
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

    private func resume(_ id: String) async throws {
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
                $0.archived = false
                $0.archivedAt = nil
            }
            if let index = catalog.workspaces.firstIndex(where: { $0.sessions.contains { $0.id == id } }) {
                catalog.workspaces[index].closed = false
            }
        }
        if session.provider != nil { try start(session) }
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
            if let persistenceError { throw RuntimeError(persistenceError) }
        case .workspace(let name, let directory):
            selected = try openWorkspace(directory, name: name)
        case .openWorkspace(let directory):
            selected = try openWorkspace(directory)
        case let .create(workspace, name, provider, directory, resume):
            if resume != nil { await refreshOwnership() }
            selected = try create(workspace: workspace, name: name, provider: provider, directory: directory, resume: resume)
        case let .importLegacy(previous, workspace):
            selected = try await importLegacy(previous, into: workspace)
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
            selected = try await fork(id, beforePrompt: target)
        case .fresh(let id):
            selected = try await startFresh(replacing: id)
        case .archive(let id):
            guard let session = state.session(id), session.native else { throw RuntimeError("Session not found") }
            try await archive([session])
        case .resume(let id):
            try await resume(id)
            selected = id
        case .restartCodex(let pid):
            guard let codexRecovery, !restartingCodex else { throw RuntimeError("Codex restart unavailable") }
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
        case .archivedMessages(let id):
            guard state.session(id)?.archived == true else { throw RuntimeError("Session is no longer archived") }
            await writes?.value
            return FlockUpdate(items: try await search.items(id))
        case .replyPreview(let id):
            guard let chat = sessions[id]?.chat, chat.status == "done", let end = sessions[id]?.liveTurnEnd,
                  let conversation = chat.conversation, conversation.items.last?.id == end else { return FlockUpdate() }
            return FlockUpdate(replyPreview: conversation.replyPreview)
        case .chat(let id, let revision, let history):
            guard let runtimeSession = sessions[id], let session = state.session(id), session.archived != true else {
                throw RuntimeError("Session unavailable")
            }
            return runtimeSession.update(for: session, revision: revision, history: history)
        case let .action(id, .sendNow(prompt)):
            try await submit(prompt, to: id, immediately: true)
        case let .action(id, action):
            let runtime = try connected(id)
            switch action {
            case .respond(let request, _):
                guard sessions[id]?.chat.cards?.contains(where: { $0.id == request }) == true else {
                    throw AgentError.requestGone(id: request)
                }
            case .rewind, .compact:
                guard let session = state.session(id), ["idle", "done"].contains(session.status),
                      sending.insert(id).inserted else { throw RuntimeError("Session is busy") }
                defer { sending.remove(id) }
                sessions[id]?.compactionArmed = false
                sessions[id]?.idleBoundary = nil
                return try await runtime.perform(action)
            default: break
            }
            return try await runtime.perform(action)
        case .send(let id, let text):
            return try await perform(.submit(session: id, prompt: PromptSubmission(text: text)))
        case .submit(let id, let prompt):
            try await submit(prompt, to: id, immediately: false)
        case .interruptAndWithdraw(let id, let clientID):
            return try await interruptAndWithdraw(id, clientID: clientID)
        case .interrupt(let id):
            try await connected(id).interrupt()
        case let .answer(id, request, choice):
            guard sessions[id]?.chat.requests.contains(where: { $0.id == request }) == true else {
                throw RuntimeError("Request no longer pending")
            }
            try await connected(id).answer(id: request, choice: choice)
        }
        return FlockUpdate(catalog: state, selected: selected)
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
                sessions[id]?.idleBoundary = nil
                return FlockUpdate(withdrawn: true)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        return FlockUpdate()
    }

    private func submit(_ prompt: PromptSubmission?, to id: String, immediately: Bool) async throws {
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
        let command = prompt.files.isEmpty ? SlashCommand(parsing: prompt.text) : nil
        let control = command.map(provider.handlesLocally) == true
        if !control {
            try transaction { catalog in
                try catalog.update(id) {
                    $0.hasSent = true
                    $0.manuallyUnread = nil
                }
            }
            applyAgentEvent(.status(.working), for: id)
        }
        // Reverting a queued or steered message could also erase the preceding work in the same turn.
        sessions[id]?.withdrawableClientID = session.status != "working" && provider.capabilities.contains(.rewind)
            && !control ? prompt.clientID : nil
        do {
            if immediately { _ = try await runtime.perform(.sendNow(prompt)) }
            else { try await runtime.submit(prompt) }
            if command?.name == "compact" || command?.name == "rewind" {
                sessions[id]?.compactionArmed = false
                sessions[id]?.idleBoundary = nil
            } else if !control {
                sessions[id]?.compactionArmed = true
            }
        } catch {
            sessions[id]?.withdrawableClientID = nil
            if !control, state.session(id)?.status == "working" {
                try transaction { catalog in
                    try catalog.update(id) {
                        $0.hasSent = session.hasSent
                        $0.manuallyUnread = session.manuallyUnread
                    }
                }
                applyAgentEvent(.status(previousActivity), for: id)
            }
            throw error
        }
    }

    package func snapshot() async throws -> Catalog {
        try await restore()
        if !reserved { try refreshTerminals() }
        return state
    }
}
