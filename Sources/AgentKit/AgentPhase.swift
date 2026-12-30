import Foundation

/// What the main agent of a session does, as the chat shows it.
///
/// Contract (pure, total):
/// - `idle` while the last item other than a provisional item is a `disconnected` notice: the agent lost its backend,
///   so no turn runs, whatever the agent status reports.
/// - Otherwise `working` during a compaction (`Conversation.compacting`), whatever the agent status reports.
/// - Otherwise `reported` when the session reports a phase from its own state (`SessionStatus.phase`), whatever the
///   Herdr agent status says; the rules below apply only without a reported phase.
/// - `idle` while the agent reports no work (Herdr agent status, or the turn state of the agent).
/// - `waitingForBackgroundAgents(n)` while the agent reports work, the last item other than a notice or a provisional
///   item is a `turnEnded` with `pendingBackgroundAgents` p, and n = p minus the background subagents that finished
///   after that item (`Subagent.changedAt` greater than its index), n > 0. The agent then runs a prompt at once
///   instead of queueing it.
/// - `working` otherwise.
public enum AgentPhase: Sendable, Hashable, Codable {
    case idle
    case working
    /// The main turn ended; the agent waits for this many background subagents (at least 1).
    case waitingForBackgroundAgents(Int)

    public init(agentWorking: Bool, conversation: Conversation, reported: AgentPhase? = nil) {
        if Self.isDisconnected(conversation) {
            self = .idle
        } else if conversation.compacting != nil {
            self = .working
        } else if let reported {
            self = reported
        } else if !agentWorking {
            self = .idle
        } else if let count = Self.pendingAgents(conversation), count > 0 {
            self = .waitingForBackgroundAgents(count)
        } else {
            self = .working
        }
    }

    /// A turn runs: the agent queues or steers a prompt sent now, and an interrupt stops the turn.
    public var isTurnRunning: Bool { self == .working }

    private static func isDisconnected(_ conversation: Conversation) -> Bool {
        guard let last = conversation.items.last(where: { !$0.isProvisional }), case let .notice(notice) = last.content else {
            return false
        }
        return notice.kind == .disconnected
    }

    /// Background subagents still running after the last turn end; nil when a turn runs or none ended.
    private static func pendingAgents(_ conversation: Conversation) -> Int? {
        let items = conversation.items
        guard let index = items.lastIndex(where: { item in
                  if case .notice = item.content { false } else { !item.isProvisional }
              }),
              case let .turnEnded(end) = items[index].content
        else { return nil }
        let reported = conversation.subagents.count { $0.isBackground && $0.isFinished && $0.changedAt > index }
        return end.pendingBackgroundAgents - reported
    }
}

/// State of the main agent of a session from the state of the agent itself, without a chat open
/// (`AgentIntegration.activities()`).
public struct SessionActivity: Sendable, Hashable {
    /// Phase as `SessionStatus.phase` reports it.
    public var phase: AgentPhase
    /// The agent or one of its subagents waits for the user to answer an approval or a question it cannot go on
    /// without; a question the agent works on beside (Codex async questions) does not count.
    public var awaitsUser: Bool

    public init(phase: AgentPhase, awaitsUser: Bool = false) {
        self.phase = phase
        self.awaitsUser = awaitsUser
    }
}
