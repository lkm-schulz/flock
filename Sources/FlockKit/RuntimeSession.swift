import AgentKit
import Foundation

struct RuntimeSession {
    struct Connection {
        let runtime: any AgentRuntime
        let generation: UUID
        let events: AsyncStream<AgentEvent>.Continuation
        let startup: Task<Void, Never>?
        let opened = Date()
    }

    // Startup failures still have a chat with an error, even without a provider connection.
    var connection: Connection?
    private(set) var timeline = ActivityTimeline()
    var historySeen = false
    var chat = FlockUpdate.Chat()
    private var updates: [(base: UUID, update: ConversationUpdate)] = []
    private(set) var liveTurnEnd: String?
    var titleTask: Task<Void, Never>?
    var withdrawableClientID: String?
    /// Message that started the current turn, and whether the turn failed for lack of a sign-in.
    var unanswered: PromptSubmission?
    var signInFailed = false
    /// The agent ended the session for lack of a sign-in.
    var lostSignIn = false
    /// Last output since the prompt that started the turn; nil before any.
    var lastAgentOutput: ContinuousClock.Instant?
    /// When the last prompt went to an agent without a running turn.
    var turnStarted: ContinuousClock.Instant?
    /// When the agent last used the prompt cache, as far as known. A prompt sent during a turn proves no request.
    var lastCacheUse: ContinuousClock.Instant? { lastAgentOutput ?? turnStarted }
    /// Latest activity in a turn that a stop of the service cut off. `recorded` comes from the catalog, because the
    /// history of Antigravity has no timestamps. Items added since the agent reconnected are no activity of the turn.
    func lastActivity(recorded: Date?) -> Date? {
        let opened = connection?.opened ?? .distantFuture
        let item = chat.conversation?.items.lazy.compactMap(\.timestamp).last { $0 <= opened }
        return [chat.details?.idleSince, item, recorded].compactMap(\.self).max()
    }
    // A compaction itself produces working and done events. Only a new prompt or a cancelled idle compaction rearms
    // the timer.
    var compactionArmed = false
    enum IdleBoundary { case running, awaitingItem }
    var idleBoundary: IdleBoundary?
    /// The turn of an idle compaction, which leaves the session as read or unread as before. Unlike `idleBoundary`,
    /// ends with a prompt sent meanwhile. Stays after the end, because providers can report the end twice.
    struct IdleTurn {
        /// `disconnected`: the agent is gone, or a shared Codex daemon continues the turn out of sight.
        enum Phase { case requested, working, disconnected, ended }
        let id = UUID()
        /// End of the turn before, which locates this turn in a reloaded history.
        let previousEnd: String?
        var phase = Phase.requested
        var cancelled = false
        var compacted = false
        var isRunning: Bool { phase == .requested || phase == .working }

        /// The interrupted end of the cancelled turn. The interruption is the work of Flock, not of the user, and
        /// leaves nothing to continue. The turn has no prompt, so an end after a prompt belongs to a later turn.
        func cancelledEnd(in update: ConversationUpdate, shown: [ConversationItem]) -> String? {
            guard cancelled else { return nil }
            let added: ArraySlice<ConversationItem>
            switch update {
            case .upsert(let items): added = items[...]
            case .reset(let items, _):
                guard let start = items.lastIndex(where: { $0.id == previousEnd }) else { return nil }
                added = items[(start + 1)...]
            default: return nil
            }
            let turn = added.prefix { if case .userPrompt = $0.content { false } else { true } }
            return turn.first { item in item.isInterruptedEnd && !shown.contains { $0.id == item.id } }?.id
        }
    }
    var idleTurn: IdleTurn?
    /// The running turn leaves the session read when it ends.
    var endsSeen = false
    /// Last known effort, the baseline for the next `SettingChange`.
    var effort: SettingChange.Value?
    /// Context last written to the message index.
    var context: ReportedContext?

    init(connection: Connection? = nil, historySeen: Bool = false) {
        self.connection = connection
        self.historySeen = historySeen
    }

    mutating func beginIdleCompaction() {
        compactionArmed = false
        idleBoundary = .running
        idleTurn = IdleTurn(previousEnd: chat.conversation?.items.last {
            if case .turnEnded = $0.content { true } else { false }
        }?.id)
        historySeen = chat.status == "idle"
    }

    /// Resumes tracking after a rejected prompt. The compaction may have ended while the prompt was on its way.
    mutating func restoreIdleTurn(_ turn: IdleTurn, seen: Bool) {
        idleTurn = turn
        historySeen = seen
        if chat.status == "idle" || chat.status == "done" { idleTurn?.phase = .ended }
        trackIdleTurn()
    }

    mutating func clearIdleCompaction() {
        idleBoundary = nil
        idleTurn = nil
    }

    /// Status without the idle compaction that runs; nil while none runs.
    var restingStatus: String? {
        guard idleTurn?.isRunning == true, chat.status != "blocked" else { return nil }
        return historySeen ? "idle" : "done"
    }

    var updateBlocker: String? {
        if !chat.requests.isEmpty || chat.cards?.isEmpty == false { return "waiting for input" }
        if chat.conversation?.queuedPrompts.isEmpty == false { return "queued prompts" }
        if chat.conversation?.backgroundShells.contains(where: \.isRunning) == true { return "running background command" }
        if chat.conversation?.subagents.allSatisfy(\.isFinished) == false { return "active subagents" }
        if chat.conversation?.compacting != nil || idleBoundary == .running { return "compacting" }
        switch chat.status {
        case "idle", "done": return nil
        case "working": return "working"
        case "blocked": return "waiting for input"
        case "connecting": return "connecting"
        default: return "unknown activity"
        }
    }

    mutating func setSeen(_ seen: Bool) {
        historySeen = seen
        liveTurnEnd = nil
        chat.status = seen ? "idle" : "done"
        chat.revision = UUID()
    }

    mutating func apply(_ event: AgentEvent, previousStatus: String) {
        if case .conversation(let update) = event, let base = chat.historyID {
            if case .reset = update {
                updates.removeAll()
            } else {
                updates.append((base, update))
                if updates.count > 128 { updates.removeFirst(64) }
            }
        }
        var event = event
        if idleTurn == nil {
            recordAgentOutput(event)
        } else if case .status(.done) = event {
            event = .idleWithHistory
        }
        chat.receive(event, historySeen: historySeen)
        trackIdleTurn()
        if case .conversation(let update) = event, let conversation = chat.conversation {
            timeline.record(update, conversation: conversation, whileIdle: idleTurn != nil)
        }
        if idleTurn == nil, chat.status == "working" || chat.status == "blocked" { historySeen = false }
        // Restoring history can also move a session to done. Only live turn ends qualify for previews.
        if chat.status != previousStatus, chat.status != "done" { liveTurnEnd = nil }
        if idleTurn == nil, case .conversation(.upsert(let items)) = event, let last = items.last, case .turnEnded = last.content {
            liveTurnEnd = last.id
            historySeen = false
        }
    }

    private mutating func trackIdleTurn() {
        guard let turn = idleTurn else { return }
        switch chat.status {
        case "working" where turn.phase == .ended: idleTurn = nil
        case "working": idleTurn?.phase = .working
        case "disconnected": if turn.isRunning { idleTurn?.phase = .disconnected }
        case "idle" where turn.phase != .requested, "done" where turn.phase != .requested: idleTurn?.phase = .ended
        default: break
        }
    }

    private mutating func recordAgentOutput(_ event: AgentEvent) {
        // History reloads and status transitions can arrive hours after the last model response.
        switch event {
        case .message("assistant", _), .delta:
            lastAgentOutput = .now
        case .conversation(.appendText(_, let part, _)) where part != .toolOutput:
            lastAgentOutput = .now
        case .conversation(.upsert(let items)):
            for item in items {
                switch item.content {
                case .assistantText, .reasoning, .plan: break
                case .tool(let tool) where tool.isRunning && chat.conversation?.containsItem(id: item.id) != true: break
                default: continue
                }
                let age = max(0, -(item.timestamp?.timeIntervalSinceNow ?? 0))
                let output = ContinuousClock.now - .seconds(age)
                lastAgentOutput = max(lastAgentOutput ?? output, output)
            }
        default: break
        }
    }

    // A reconnect or a slow reader outside the retained update log gets a complete snapshot.
    func update(for session: Catalog.Session, revision: UUID?, history: UUID?) -> FlockUpdate {
        var chat = chat
        if revision == chat.revision { return FlockUpdate() }
        if chat.conversation != nil {
            chat.messages = []
            if let history {
                if history == chat.historyID {
                    chat.changes = []
                } else if let start = updates.firstIndex(where: { $0.base == history }) {
                    chat.changes = updates[start...].map(\.update)
                }
                if chat.changes != nil { chat.conversation = nil }
            }
        }
        var details = chat.details ?? SessionStatus()
        if chat.status == "blocked", let approval = chat.cards?.first(where: { card in
            if case .approval = card.kind { return card.blocksTurn }
            return false
        }) {
            details.idleSince = lastAgentOutput.map {
                Date(timeIntervalSinceNow: -TimeInterval((.now - $0).components.seconds))
            } ?? approval.created
        }
        details.currentDirectory = details.currentDirectory ?? session.directory
        details.sessionName = session.name
        details.sessionID = session.sessionID
        details.settingChanges = session.settingChanges
        chat.details = details
        return FlockUpdate(chat: chat)
    }
}

private extension ConversationItem {
    var isInterruptedEnd: Bool {
        switch content {
        case .turnEnded(let end): end.outcome == .interrupted
        case .notice(let notice): notice.kind == .interrupted
        default: false
        }
    }
}

extension FlockUpdate.Chat {
    enum Withdrawal {
        case waiting, ineligible, rewind(String)
    }

    func withdrawal(for clientID: String) -> Withdrawal {
        guard ["working", "idle", "done"].contains(status) else { return .ineligible }
        guard let conversation, let marker = conversation.items.last else { return .waiting }
        guard conversation.queuedPrompts.isEmpty, conversation.compacting == nil else { return .ineligible }
        let preceding = conversation.items.dropLast()
        if marker.isInterruptedEnd {
            guard status != "working" else { return .waiting }
            guard let item = preceding.last, case let .userPrompt(prompt) = item.content,
                  prompt.clientID == clientID else { return .ineligible }
            return .rewind(item.id)
        }
        let answered = preceding.contains { item in
            if case let .userPrompt(prompt) = item.content { return prompt.clientID == clientID }
            return false
        }
        return answered ? .ineligible : .waiting
    }
}
