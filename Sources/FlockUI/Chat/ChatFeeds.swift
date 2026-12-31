import AgentKit
import Foundation
import HerdrKit
import Observation
import PerfKit

extension Conversation {
    fileprivate func withdrawnTail(clientID: String) -> Set<String>? {
        guard let last = items.last else { return nil }
        let interrupted = switch last.content {
        case .turnEnded(let end): end.outcome == .interrupted
        case .notice(let notice): notice.kind == .interrupted
        default: false
        }
        guard let item = interrupted ? items.dropLast().last : last,
              case let .userPrompt(prompt) = item.content, prompt.clientID == clientID else { return nil }
        return [item.id, last.id]
    }

    func transcriptBlocks(
        running: Bool, replaced: Set<String>, steeredPrompts: Set<String> = [], settingChanges: [SettingChange]
    ) -> [ConversationBlock] {
        let interval = Perf.begin("chat.blocks", .chat)
        defer { Perf.end(interval, units: items.count) }
        let finished = subagents.filter(\.isFinished).map(\.entryID)
        let shown = replaced.isEmpty ? items : items.filter { !replaced.contains($0.id) }
        return ConversationTurns.blocks(
            shown, isWorking: running, finishedSubagents: Set(finished), steeredPrompts: steeredPrompts,
            settingChanges: settingChanges
        )
    }
}

/// Conversation state of one agent session, followed from its `AgentSession` streams. Outlives the chat view, so
/// showing the session again reads no history.
@MainActor @Observable
final class ChatFeed {
    let session: any AgentSession
    var id: AgentSessionID { session.id }
    @ObservationIgnored let arrivals = ChatArrivals()
    private(set) var conversation = Conversation()
    private(set) var withdrawalAwaitingIdle = false
    @ObservationIgnored private var withdrawnClientID: String?
    @ObservationIgnored private var beforeWithdrawal: Conversation?
    @ObservationIgnored private var cachedBlocks: (running: Bool, replaced: Set<String>, blocks: [ConversationBlock])?
    // A live prompt without a turn end splits the transcript, but the earlier steps still belong to the active turn.
    @ObservationIgnored private var steeredPrompts: Set<String> = []
    // A live turn end can arrive before idle. History ending at the same boundary can already have a new turn.
    @ObservationIgnored private var awaitingIdle = false
    // Claude can remove live text and insert the saved reply before the next render rebuilds cachedBlocks.
    @ObservationIgnored private var lastRenderedRunning = false
    @ObservationIgnored private var provisionalIndices: [Int]?
    /// SwiftUI can evaluate a view body synchronously in the change notification of `conversation`. Values derived then
    /// may belong to the old conversation, so the caches store nothing while the flag is set.
    @ObservationIgnored private var isChangingConversation = false

    func blocks(running: Bool, replaced: Set<String>) -> [ConversationBlock] {
        // Keep the view subscribed to conversation changes on cache hits.
        let current = conversation
        let settingChanges = settingChanges
        if !isChangingConversation {
            lastRenderedRunning = running
            if !running && status?.phase == nil { awaitingIdle = false }
        }
        let running = running && !awaitingIdle && !withdrawalAwaitingIdle
        if let cachedBlocks, cachedBlocks.running == running, cachedBlocks.replaced == replaced {
            return cachedBlocks.blocks
        }
        let blocks = current.transcriptBlocks(
            running: running, replaced: replaced, steeredPrompts: steeredPrompts, settingChanges: settingChanges
        )
        if !isChangingConversation { cachedBlocks = (running, replaced, blocks) }
        return blocks
    }

    var provisionalReplies: [ConversationItem] {
        let items = conversation.items
        let indices = provisionalIndices ?? items.indices.filter { items[$0].isProvisional }
        if !isChangingConversation { provisionalIndices = indices }
        return ConversationTurns.provisionalReplies(indices.map { items[$0] })
    }

    /// Running background shells of `conversation`. Derived once per shell list change: a chat view body runs on every
    /// key scroll step.
    private(set) var runningShells: [BackgroundShell] = []
    /// The conversation stream delivered its first element; until then the conversation loads.
    private(set) var loaded = false
    /// Reason the conversation stream failed; nil while the stream runs. The conversation keeps the items read before
    /// the failure.
    private(set) var failure: String?
    /// Latest session status; kept while the session is hidden, where the status stream is not followed.
    private(set) var status: SessionStatus?
    /// `settingChanges` of `status`, apart from it because the status changes far more often than the blocks.
    private var settingChanges: [SettingChange] = []
    /// Pending requests of the session; kept while hidden, where the request stream is not followed.
    private(set) var requests: [AgentRequest] = []

    @ObservationIgnored fileprivate var shownStreams: [Task<Void, Never>] = []
    @ObservationIgnored fileprivate var conversationTask: Task<Void, Never>?
    @ObservationIgnored fileprivate var expiryTask: Task<Void, Never>?
    var visibleStatus: SessionStatus? { viewers > 0 ? status : nil }
    fileprivate var viewers = 0
    @ObservationIgnored private let batchInterval: Duration
    /// Updates received since the last applied batch, in stream order.
    @ObservationIgnored private var batch: [ConversationUpdate] = []
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var lastBatch: ContinuousClock.Instant?
    /// Batches applied to `conversation` so far.
    @ObservationIgnored private(set) var appliedBatches = 0

    fileprivate init(session: any AgentSession, batchInterval: Duration) {
        self.session = session
        self.batchInterval = batchInterval
    }

    fileprivate func followConversation() {
        conversationTask?.cancel()
        cancelBatch()
        cachedBlocks = nil
        provisionalIndices = nil
        arrivals.reset()
        awaitingIdle = false
        lastRenderedRunning = false
        steeredPrompts.removeAll()
        withdrawalAwaitingIdle = false
        withdrawnClientID = nil
        beforeWithdrawal = nil
        changeConversation { $0 = Conversation() }
        runningShells = []
        loaded = false
        failure = nil
        let updates = session.conversation()
        conversationTask = Task { [weak self] in
            do {
                for try await update in updates {
                    guard let self else { return }
                    self.receive(update)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.applyBatch()
                self?.failure = error.localizedDescription
            }
        }
    }

    /// Applies a live delta at once when no batch was applied within `batchInterval`, else with the next batch. Any
    /// other update applies at once, together with the deltas waiting before it: merging history pages into one change
    /// makes the lazy transcript draw blank below a tall reply more often (`docs/design-rationale.md`).
    private func receive(_ update: ConversationUpdate) {
        batch.append(update)
        if case .appendText = update {} else {
            batchTask?.cancel()
            batchTask = nil
            applyBatch()
            return
        }
        guard batchTask == nil else { return }
        let now = ContinuousClock.now
        let due = lastBatch.map { $0 + batchInterval } ?? now
        if due <= now {
            applyBatch()
            return
        }
        batchTask = Task { [weak self] in
            try? await Task.sleep(until: due)
            guard !Task.isCancelled, let self else { return }
            self.batchTask = nil
            self.applyBatch()
        }
    }

    /// One mutation of `conversation` for every update received since the last batch, so the views update once.
    private func applyBatch() {
        guard !batch.isEmpty else { return }
        let wasWorking = status?.phase?.isTurnRunning ?? lastRenderedRunning
        let updates = batch
        batch = []
        lastBatch = ContinuousClock.now
        appliedBatches += 1
        Perf.event("chat.feed.batch", .live, units: updates.count)
        var receivedReset = false
        var shells: [BackgroundShell]?
        for update in updates {
            switch update {
            case .reset, .upsert, .remove:
                if case .reset = update { receivedReset = true }
                if case let .remove(ids) = update { arrivals.willRemove(ids, from: conversation.items) }
                cachedBlocks = nil
                provisionalIndices = nil
            case let .appendText(id, _, _):
                // Provisional items never enter turn blocks. Other streams can still edit committed items.
                if cachedBlocks != nil, provisionalIndices?.contains(where: { conversation.items[$0].id == id }) != true {
                    cachedBlocks = nil
                }
            case .subagents:
                cachedBlocks = nil
            case let .backgroundShells(list):
                shells = list
            case .title, .compacting, .queuedPrompts:
                break
            }
        }
        let count = conversation.items.count
        let previousLast = receivedReset || withdrawalAwaitingIdle ? conversation.items.last : nil
        changeConversation { $0.apply(updates) }
        // A new turn can start between polls without an intervening idle status.
        if withdrawalAwaitingIdle, previousLast?.id != conversation.items.last?.id {
            withdrawalAwaitingIdle = false
        }
        if receivedReset {
            arrivals.reset()
            // A refresh can finish the visible turn or just prepend history at the same boundary.
            if let previousLast, let last = conversation.items.last, case .turnEnded = last.content {
                if previousLast.id != last.id {
                    let turn = conversation.items.dropLast().reversed().lazy.prefix(while: \.isTurnContent)
                    awaitingIdle = wasWorking && turn.contains { item in
                        if item.id == previousLast.id { return true }
                        guard previousLast.isProvisional, case let .assistantText(text) = previousLast.content,
                              !text.isEmpty, case let .assistantText(saved) = item.content else { return false }
                        return saved.hasPrefix(text)
                    }
                }
            } else {
                awaitingIdle = false
            }
            // Older history can arrive during Send Now. Keep only prompts from the unfinished turn.
            if !steeredPrompts.isEmpty {
                let tail = conversation.items.reversed().prefix { item in
                    if case .turnEnded = item.content { return false }
                    return true
                }
                steeredPrompts.formIntersection(tail.map(\.id))
            }
        } else if loaded {
            let appended = conversation.items.dropFirst(count)
            if case .turnEnded = conversation.items.last?.content {
                if !appended.isEmpty { awaitingIdle = wasWorking }
            } else {
                awaitingIdle = false
            }
            for item in appended {
                switch item.content {
                case .turnEnded: steeredPrompts.removeAll()
                case .userPrompt where wasWorking: steeredPrompts.insert(item.id)
                default: break
                }
            }
            arrivals.record(appended)
        }
        if receivedReset, !loaded { loaded = true }
        if let running = shells?.filter(\.isRunning), running != runningShells { runningShells = running }
    }

    /// The command reply can precede both the interrupted turn and the rewind on the conversation stream.
    func didWithdraw(clientID: String) {
        withdrawnClientID = clientID
        cachedBlocks = nil
        provisionalIndices = nil
        withdrawalAwaitingIdle = status?.phase?.isTurnRunning ?? lastRenderedRunning
        changeConversation { _ in }
    }

    /// The only way to change `conversation`; callers clear the affected caches first.
    private func changeConversation(_ change: (inout Conversation) -> Void) {
        isChangingConversation = true
        defer { isChangingConversation = false }
        guard let withdrawnClientID else {
            change(&conversation)
            return
        }
        // Keep the stream base intact so a late interruption still has a prompt to match.
        func apply(to current: inout Conversation) {
            let wasHidden = beforeWithdrawal != nil
            if let beforeWithdrawal { current = beforeWithdrawal }
            beforeWithdrawal = nil
            change(&current)
            if let ids = current.withdrawnTail(clientID: withdrawnClientID) {
                beforeWithdrawal = current
                current.apply(.remove(ids))
            } else if wasHidden {
                self.withdrawnClientID = nil
            }
        }
        apply(to: &conversation)
    }

    private func cancelBatch() {
        batchTask?.cancel()
        batchTask = nil
        batch = []
        lastBatch = nil
    }

    /// Follows status and requests while the session shows.
    fileprivate func followShownStreams() {
        let statusUpdates = session.status()
        let requestUpdates = session.requests()
        shownStreams = [
            Task { [weak self] in
                for await status in statusUpdates {
                    guard let self else { return }
                    Perf.event("chat.status.update", .live)
                    if status.phase?.isTurnRunning == false && (self.awaitingIdle || self.withdrawalAwaitingIdle || !self.steeredPrompts.isEmpty) {
                        self.withdrawalAwaitingIdle = false
                        self.awaitingIdle = false
                        self.steeredPrompts.removeAll()
                        self.cachedBlocks = nil
                    }
                    self.status = status
                    let changes = status.settingChanges ?? []
                    if changes != self.settingChanges {
                        self.cachedBlocks = nil
                        self.settingChanges = changes
                    }
                }
            },
            Task { [weak self] in
                for await requests in requestUpdates {
                    guard let self else { return }
                    if requests != self.requests { self.requests = requests }
                }
            },
        ]
    }

    fileprivate func stopShownStreams() {
        shownStreams.forEach { $0.cancel() }
        shownStreams = []
    }

    fileprivate func stop() {
        conversationTask?.cancel()
        cancelBatch()
        expiryTask?.cancel()
        stopShownStreams()
        conversationTask = nil
        expiryTask = nil
    }
}

/// The `ChatFeed` of every shown agent session, plus the most recently hidden or preloaded ones.
///
/// Contract:
/// - `open` returns the feed of a session and counts one viewer; every `open` pairs with one `close` of the returned
///   feed. Views showing the same session share one feed and one subscription per stream.
/// - A feed follows `AgentSession.conversation()` from its first `open` until eviction, also while hidden, so showing
///   it again reads no history. It follows `status()` and `requests()` only while it has a viewer.
/// - A hidden feed (no viewer) stays cached for `idleExpiry`; beyond `capacity` hidden feeds, the least recently
///   hidden one is evicted. Eviction cancels every stream of the feed.
/// - `preload` creates the feed of a session not yet cached and follows its conversation, with no viewer: the feed
///   counts as hidden, ranked as the most recently hidden one, so a preload evicts only feeds hidden before it and never
///   a shown feed. A preload of a cached session changes nothing. The first `open` afterwards starts the shown-only
///   streams.
/// - A failed conversation stream sets `ChatFeed.failure`; the feed reads the conversation again on its next `open` or
///   on `retry`.
/// - `feed(for:)` looks up without creating, so a view can read a cached feed in its first frame.
/// - A feed applies live deltas (`.appendText`) in batches, at most one per `batchInterval`: a delta after a quiet
///   interval applies at once, later ones wait for the end of the interval and apply together, in stream order. Any
///   other update applies at once, with the deltas waiting before it. Every batch is one change of
///   `ChatFeed.conversation`, so a stream of deltas updates the views at most once per interval.
@MainActor @Observable
final class ChatFeeds {
    @ObservationIgnored let capacity: Int
    @ObservationIgnored let idleExpiry: Duration
    @ObservationIgnored let batchInterval: Duration
    private var feeds: [AgentSessionID: ChatFeed] = [:]
    /// Sessions without viewer, least recently hidden first.
    @ObservationIgnored private var hidden: [AgentSessionID] = []

    init(capacity: Int = 6, idleExpiry: Duration = .seconds(600), batchInterval: Duration = .milliseconds(100)) {
        self.capacity = capacity
        self.idleExpiry = idleExpiry
        self.batchInterval = batchInterval
    }

    func feed(for session: AgentSessionID) -> ChatFeed? { feeds[session] }

    /// Sessions with a feed, shown or cached.
    var sessions: Set<AgentSessionID> { Set(feeds.keys) }

    func open(_ session: any AgentSession) -> ChatFeed {
        let feed: ChatFeed
        if let cached = feeds[session.id] {
            feed = cached
            hidden.removeAll { $0 == session.id }
            feed.expiryTask?.cancel()
            feed.expiryTask = nil
            if feed.failure != nil { feed.followConversation() }
        } else {
            feed = ChatFeed(session: session, batchInterval: batchInterval)
            feed.followConversation()
            feeds[session.id] = feed
        }
        if feed.viewers == 0 { feed.followShownStreams() }
        feed.viewers += 1
        return feed
    }

    /// Reads the conversation of `session` ahead of its first showing (contract above).
    func preload(_ session: any AgentSession) {
        guard feeds[session.id] == nil else { return }
        Perf.event("chat.feed.preload", .chat)
        let feed = ChatFeed(session: session, batchInterval: batchInterval)
        feed.followConversation()
        feeds[session.id] = feed
        hide(feed)
    }

    /// Reads the conversation of a failed `feed` again; no effect on a feed whose stream runs or that was evicted.
    func retry(_ feed: ChatFeed) {
        guard feeds[feed.id] === feed, feed.failure != nil else { return }
        feed.followConversation()
    }

    func close(_ feed: ChatFeed) {
        guard feeds[feed.id] === feed, feed.viewers > 0 else { return }
        feed.viewers -= 1
        guard feed.viewers == 0 else { return }
        feed.stopShownStreams()
        hide(feed)
    }

    private func hide(_ feed: ChatFeed) {
        hidden.append(feed.id)
        let expiry = idleExpiry
        feed.expiryTask = Task { [weak self, weak feed] in
            try? await Task.sleep(for: expiry)
            guard !Task.isCancelled, let self, let feed else { return }
            self.evict(feed.id)
        }
        while hidden.count > capacity { evict(hidden[0]) }
    }

    private func evict(_ session: AgentSessionID) {
        hidden.removeAll { $0 == session }
        guard let feed = feeds[session], feed.viewers == 0 else { return }
        feed.stop()
        feeds[session] = nil
    }
}
