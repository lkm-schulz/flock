import AgentKit
import Foundation
import HerdrKit
import PerfKit
import Synchronization

/// Sources a Claude Code session reads, shared by every `ClaudeSession` of an integration.
public struct ClaudeSessionSources: Sendable {
    public var transcripts: any TranscriptSource
    public var liveStreams: any LiveStreamSource
    public var compactions: any CompactionSource
    public var status: any StatusSource
    /// Herdr reports the agent of the session working; ends a compaction without end signal (`CompactionState`).
    public var agentWorking: @Sendable (ClaudeSessionID) async -> Bool

    public init(
        transcripts: any TranscriptSource, liveStreams: any LiveStreamSource, compactions: any CompactionSource,
        status: any StatusSource, agentWorking: @escaping @Sendable (ClaudeSessionID) async -> Bool
    ) {
        self.transcripts = transcripts
        self.liveStreams = liveStreams
        self.compactions = compactions
        self.status = status
        self.agentWorking = agentWorking
    }
}

/// The conversation and status of one Claude Code session, assembled from transcript, live stream, compaction events
/// and statusline, served to every subscriber of `ClaudeSession.conversation()` and `status()`.
///
/// Contract:
/// - One model per session while it has subscribers (`ClaudeSessionModels`); subscribers share one subscription per
///   source.
/// - Follows the transcript while it has any subscriber; live stream and compaction events while it has conversation
///   subscribers, restarting from the history their sources replay; the statusline while it has status subscribers.
/// - Conversation subscribers get a `.reset` once the transcript source delivered its first element, then the side
///   values (title, subagents, background shells, compaction), then changes. Every transcript snapshot yields a `.reset`;
///   appended lines, live text and compaction yield `ConversationDiff` updates.
/// - A transcript failure finishes every conversation subscriber with the error; the next conversation subscriber reads
///   the transcript again.
/// - Status subscribers get the status once the transcript or statusline delivered, then every change.
actor ClaudeSessionModel {
    let session: ClaudeSessionID
    private let sources: ClaudeSessionSources

    private var transcript = Transcript()
    private var loaded = false
    private var complete = false
    private var live = LiveMessages()
    private var compaction = CompactionState()
    private var snapshot: StatusSnapshot?
    private var shownMode = ShownPermissionMode()

    /// Last published values.
    private var entries: [TranscriptEntry] = []
    private var entryItems: [ConversationItem] = []
    private var items: [ConversationItem] = []
    private var title: String?
    private var subagents: [Subagent] = []
    private var shells: [BackgroundShell] = []
    private var compacting: Compacting?
    private var status: SessionStatus?

    private var conversationSubscribers: [UUID: AsyncThrowingStream<ConversationUpdate, Error>.Continuation] = [:]
    private var statusSubscribers: [UUID: AsyncStream<SessionStatus>.Continuation] = [:]
    private var transcriptTask: Task<Void, Never>?
    private var conversationTasks: [Task<Void, Never>] = []
    private var compactionTimer: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?

    init(session: ClaudeSessionID, sources: ClaudeSessionSources) {
        self.session = session
        self.sources = sources
    }

    // MARK: Subscribers

    func addConversation(_ id: UUID, _ continuation: AsyncThrowingStream<ConversationUpdate, Error>.Continuation) {
        conversationSubscribers[id] = continuation
        if transcriptTask == nil { followTranscript() }
        if conversationTasks.isEmpty { followConversationSources() }
        if loaded {
            continuation.yield(.reset(items, isComplete: complete))
            for update in sideValues() { continuation.yield(update) }
        }
    }

    func removeConversation(_ id: UUID) {
        conversationSubscribers[id] = nil
        if conversationSubscribers.isEmpty { stopConversationSources() }
        stopIfUnused()
    }

    func addStatus(_ id: UUID, _ continuation: AsyncStream<SessionStatus>.Continuation) {
        statusSubscribers[id] = continuation
        if transcriptTask == nil { followTranscript() }
        if statusTask == nil { followStatus() }
        if let status { continuation.yield(status) }
    }

    func removeStatus(_ id: UUID) {
        statusSubscribers[id] = nil
        if statusSubscribers.isEmpty {
            statusTask?.cancel()
            statusTask = nil
        }
        stopIfUnused()
    }

    private func stopIfUnused() {
        guard conversationSubscribers.isEmpty, statusSubscribers.isEmpty else { return }
        transcriptTask?.cancel()
        transcriptTask = nil
    }

    // MARK: Controls

    /// Hides the entry `promptID` and every later one until the next transcript record (`Transcript.rewind`).
    func rewind(before promptID: String) {
        transcript.rewind(before: promptID)
        transcriptChanged(reset: false)
    }

    /// The footer showed `mode` after a mode change from the app (`ShownPermissionMode`).
    func footerRead(_ mode: PermissionMode) {
        shownMode.footerRead(mode, transcript: transcript.permissionMode)
        publishStatus()
    }

    // MARK: Sources

    private func followTranscript() {
        transcript = Transcript()
        loaded = false
        let session = session
        let source = sources.transcripts
        transcriptTask = Task { [weak self] in
            do {
                for try await update in source.lines(TranscriptID(session: session)) {
                    guard let self else { return }
                    switch update {
                    case let .snapshot(lines, complete):
                        // Rebuilding a long transcript takes tens of milliseconds; off the actor, live text keeps
                        // flowing meanwhile.
                        let built = await Task.detached { Transcript(lines: lines) }.value
                        guard !Task.isCancelled else { return }
                        await self.replace(built, complete: complete)
                    case .appended:
                        await self.append(update)
                    }
                }
            } catch {
                await self?.transcriptFailed(error)
            }
        }
    }

    private func replace(_ built: Transcript, complete: Bool) {
        transcript = built
        self.complete = complete
        transcriptChanged(reset: true)
    }

    private func append(_ update: TranscriptUpdate) {
        transcript.apply(update)
        transcriptChanged(reset: false)
    }

    private func transcriptFailed(_ error: any Error) {
        transcriptTask = nil
        loaded = false
        for continuation in conversationSubscribers.values { continuation.finish(throwing: error) }
    }

    private func followConversationSources() {
        let session = session
        let liveSource = sources.liveStreams
        let compactions = sources.compactions
        live = LiveMessages()
        compaction = CompactionState()
        conversationTasks = [
            Task { [weak self] in
                for await deltas in liveSource.deltas(for: session) {
                    guard let self else { return }
                    Perf.event("chat.live.deltas", .live, units: deltas.count)
                    await self.applyLive(deltas)
                }
            },
            Task { [weak self] in
                for await events in compactions.events(for: session) {
                    guard let self else { return }
                    Perf.event("chat.compaction.events", .live, units: events.count)
                    await self.applyCompaction(events)
                }
            },
            // The only removal of a stale live message while neither deltas nor transcript records arrive.
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard let self else { return }
                    await self.expireLive()
                }
            },
        ]
    }

    private func stopConversationSources() {
        conversationTasks.forEach { $0.cancel() }
        conversationTasks = []
        compactionTimer?.cancel()
        compactionTimer = nil
    }

    private func applyLive(_ deltas: [LiveDelta]) {
        live.apply(deltas)
        live.expire()
        publishConversation(reset: false)
    }

    private func expireLive() {
        guard !live.messages.isEmpty else { return }
        live.expire()
        publishConversation(reset: false)
    }

    private func applyCompaction(_ events: [CompactionEvent]) async {
        compaction.apply(events)
        compaction.prune(against: transcript.entries)
        compaction.update(agentWorking: await sources.agentWorking(session))
        publishConversation(reset: false)
    }

    /// Ends a compaction the user cancelled or Claude Code abandoned: neither writes an end signal (`CompactionState`).
    private func watchCompaction() {
        guard compaction.isActive, compactionTimer == nil else { return }
        compactionTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, await self.updateCompaction() else { return }
            }
        }
    }

    /// False once no compaction runs.
    private func updateCompaction() async -> Bool {
        compaction.update(agentWorking: await sources.agentWorking(session))
        publishConversation(reset: false)
        guard compaction.isActive else {
            compactionTimer = nil
            return false
        }
        return true
    }

    private func followStatus() {
        let session = session
        let source = sources.status
        statusTask = Task { [weak self] in
            for await snapshot in source.status(for: session) {
                guard let self else { return }
                Perf.event("chat.status.update", .live)
                await self.setSnapshot(snapshot)
            }
        }
    }

    private func setSnapshot(_ snapshot: StatusSnapshot) {
        self.snapshot = snapshot
        publishStatus()
    }

    // MARK: Publishing

    private func transcriptChanged(reset: Bool) {
        loaded = true
        live.prune(against: transcript.entries)
        compaction.prune(against: transcript.entries)
        publishConversation(reset: reset, transcriptChanged: true)
        publishStatus()
    }

    private func publishConversation(reset: Bool, transcriptChanged: Bool = false) {
        guard loaded else { return }
        if transcriptChanged { mapEntries() }
        let new = entryItems + ClaudeConversation.liveItems(live)
        var updates: [ConversationUpdate] = reset
            ? [.reset(new, isComplete: complete)]
            : ConversationDiff.updates(from: items, to: new)
        items = new
        if transcriptChanged {
            let title = transcript.title
            if title != self.title || reset {
                self.title = title
                updates.append(.title(title))
            }
            let subagents = SubagentTracker.subagents(in: transcript)
            if subagents != self.subagents || reset {
                self.subagents = subagents
                updates.append(.subagents(subagents))
            }
            let shells = BackgroundShellTracker.shells(in: transcript)
            if shells != self.shells || reset {
                self.shells = shells
                updates.append(.backgroundShells(shells))
            }
        }
        let compacting = ClaudeConversation.compacting(compaction)
        if compacting != self.compacting || reset {
            self.compacting = compacting
            updates.append(.compacting(compacting))
        }
        if compaction.isActive { watchCompaction() }
        for update in updates {
            for continuation in conversationSubscribers.values { continuation.yield(update) }
        }
    }

    /// Maps entries to items, reusing the items of unchanged entries at the same position.
    private func mapEntries() {
        let new = transcript.entries
        entryItems = new.enumerated().map { index, entry in
            index < entries.count && entries[index] == entry ? entryItems[index] : ClaudeConversation.item(entry)
        }
        entries = new
    }

    private func sideValues() -> [ConversationUpdate] {
        [.title(title), .subagents(subagents), .backgroundShells(shells), .compacting(compacting)]
    }

    private func publishStatus() {
        guard loaded || snapshot != nil else { return }
        let status = ClaudeSettings.sessionStatus(
            snapshot, transcriptModel: transcript.model, transcriptEffort: transcript.effort,
            mode: shownMode.mode(transcript: transcript.permissionMode)
        )
        guard status != self.status else { return }
        self.status = status
        for continuation in statusSubscribers.values { continuation.yield(status) }
    }
}

/// The `ClaudeSessionModel` of every session with subscribers. Thread-safe.
///
/// Contract: `conversation` and `status` streams of the same session share one model; the model of a session without
/// subscribers is dropped, so the next subscriber starts from the sources again.
final class ClaudeSessionModels: Sendable {
    private struct Entry {
        var model: ClaudeSessionModel
        var subscribers: Int
    }

    let sources: ClaudeSessionSources
    private let models = Mutex<[ClaudeSessionID: Entry]>([:])

    init(sources: ClaudeSessionSources) {
        self.sources = sources
    }

    /// The model of `session` while it has subscribers; nil otherwise. For controls that change shown state.
    func existing(_ session: ClaudeSessionID) -> ClaudeSessionModel? {
        models.withLock { $0[session]?.model }
    }

    func conversation(_ session: ClaudeSessionID) -> AsyncThrowingStream<ConversationUpdate, Error> {
        let (stream, continuation) = AsyncThrowingStream<ConversationUpdate, Error>.makeStream()
        let model = attach(session)
        let id = UUID()
        let start = Task { await model.addConversation(id, continuation) }
        continuation.onTermination = { [weak self] _ in
            Task {
                await start.value
                await model.removeConversation(id)
                self?.detach(session)
            }
        }
        return stream
    }

    func status(_ session: ClaudeSessionID) -> AsyncStream<SessionStatus> {
        let (stream, continuation) = AsyncStream<SessionStatus>.makeStream()
        let model = attach(session)
        let id = UUID()
        let start = Task { await model.addStatus(id, continuation) }
        continuation.onTermination = { [weak self] _ in
            Task {
                await start.value
                await model.removeStatus(id)
                self?.detach(session)
            }
        }
        return stream
    }

    private func attach(_ session: ClaudeSessionID) -> ClaudeSessionModel {
        models.withLock { models in
            if var entry = models[session] {
                entry.subscribers += 1
                models[session] = entry
                return entry.model
            }
            let model = ClaudeSessionModel(session: session, sources: sources)
            models[session] = Entry(model: model, subscribers: 1)
            return model
        }
    }

    private func detach(_ session: ClaudeSessionID) {
        models.withLock { models in
            guard var entry = models[session] else { return }
            entry.subscribers -= 1
            models[session] = entry.subscribers > 0 ? entry : nil
        }
    }
}
