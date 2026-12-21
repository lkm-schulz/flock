import AgentKit
import Foundation

struct RuntimeSession {
    struct Connection {
        let runtime: any AgentRuntime
        let generation: UUID
        let events: AsyncStream<AgentEvent>.Continuation
        let startup: Task<Void, Never>?
    }

    // Startup failures still have a chat with an error, even without a provider connection.
    var connection: Connection?
    var historySeen = false
    var chat = FlockUpdate.Chat()
    private var updates: [(base: UUID, update: ConversationUpdate)] = []
    private(set) var liveTurnEnd: String?
    var titleTask: Task<Void, Never>?
    var withdrawableClientID: String?
    private(set) var idleSince: ContinuousClock.Instant?
    // A compaction itself produces working and done events. Only a new prompt rearms the timer.
    var compactionArmed = false
    enum IdleBoundary { case running, awaitingItem }
    var idleBoundary: IdleBoundary?

    init(connection: Connection? = nil, historySeen: Bool = false) {
        self.connection = connection
        self.historySeen = historySeen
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
        chat.receive(event, historySeen: historySeen)
        if chat.status == "working" || chat.status == "blocked" { historySeen = false }
        // Restoring history can also move a session to done. Only live turn ends qualify for previews.
        if chat.status != previousStatus, chat.status != "done" { liveTurnEnd = nil }
        if case .conversation(.upsert(let items)) = event, let last = items.last, case .turnEnded = last.content {
            liveTurnEnd = last.id
            historySeen = false
        }
        idleSince = chat.idleForCompaction ? (idleSince ?? .now) : nil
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
        details.currentDirectory = details.currentDirectory ?? session.directory
        details.sessionName = session.name
        details.sessionID = session.sessionID
        chat.details = details
        return FlockUpdate(chat: chat)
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
        let interrupted = switch marker.content {
        case .turnEnded(let end): end.outcome == .interrupted
        case .notice(let notice): notice.kind == .interrupted
        default: false
        }
        let preceding = conversation.items.dropLast()
        if interrupted {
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
