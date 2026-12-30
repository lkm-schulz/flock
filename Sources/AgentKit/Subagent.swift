import Foundation

/// Totals of one subagent run, as the agent reports them at its end.
public struct SubagentUsage: Sendable, Hashable, Codable {
    public var tokens: Int?
    public var toolUses: Int?
    public var durationMilliseconds: Int?

    public init(tokens: Int? = nil, toolUses: Int? = nil, durationMilliseconds: Int? = nil) {
        self.tokens = tokens
        self.toolUses = toolUses
        self.durationMilliseconds = durationMilliseconds
    }

    public var isEmpty: Bool { tokens == nil && toolUses == nil && durationMilliseconds == nil }
}

/// One subagent of a session (Claude Code: derived from its `Task`/`Agent` call by `SubagentTracker`; Codex:
/// `subAgentActivity` items and `collabAgentToolCall` spawns, `CodexSubagents`).
public struct Subagent: Identifiable, Sendable, Hashable, Codable {
    public enum State: Sendable, Hashable, Codable {
        case running, completed, failed
        /// Killed, stopped with the session, or interrupted by the user.
        case stopped
    }

    /// Id of the starting tool (`ToolUse.id`).
    public var id: String
    /// Id of the conversation item holding the starting tool (scroll target).
    public var entryID: String
    /// Id of the subagent conversation (Claude Code `agentId`, Codex thread id); nil until the agent reports it.
    public var agentID: String?
    public var agentType: String?
    public var description: String
    public var isBackground: Bool
    public var state: State
    /// Start of the current run: the starting tool, or the message that resumed the subagent.
    public var started: Date?
    /// Length of the last finished run; nil while running or when the agent reported none.
    public var durationMilliseconds: Int?
    /// Totals of the last finished run.
    public var usage: SubagentUsage?
    /// Reason of a failure or stop, one line.
    public var detail: String?
    /// Number of conversation items before the latest state change (start, resume or end).
    public var changedAt: Int

    public var isFinished: Bool { state != .running }

    public init(
        id: String, entryID: String, agentID: String? = nil, agentType: String? = nil, description: String,
        isBackground: Bool = false, state: State, started: Date? = nil, durationMilliseconds: Int? = nil,
        usage: SubagentUsage? = nil, detail: String? = nil, changedAt: Int = 0
    ) {
        self.id = id
        self.entryID = entryID
        self.agentID = agentID
        self.agentType = agentType
        self.description = description
        self.isBackground = isBackground
        self.state = state
        self.started = started
        self.durationMilliseconds = durationMilliseconds
        self.usage = usage
        self.detail = detail
        self.changedAt = changedAt
    }

    /// Milliseconds of the current run at `now` while running, else the length of the finished run.
    public func elapsedMilliseconds(at now: Date) -> Int? {
        guard state == .running else { return durationMilliseconds }
        return started.map { max(0, Int(now.timeIntervalSince($0) * 1000)) }
    }
}

/// Subagents of a session grouped for display.
public struct SubagentList: Sendable, Hashable {
    /// Running subagents in start order.
    public var running: [Subagent] = []
    /// Subagents that finished during the current turn (since the latest user prompt), in finish order.
    public var recent: [Subagent] = []
    /// Subagents that finished before the current turn, in finish order.
    public var earlier: [Subagent] = []

    public init(running: [Subagent] = [], recent: [Subagent] = [], earlier: [Subagent] = []) {
        self.running = running
        self.recent = recent
        self.earlier = earlier
    }

    /// `subagents` grouped by `turnStart`, the item count before the latest user prompt or slash command: running
    /// subagents in `running`, subagents whose latest change (`Subagent.changedAt`) is at or after `turnStart` in
    /// `recent`, the others in `earlier`; finished groups sorted by `changedAt`.
    public init(subagents: [Subagent], turnStart: Int) {
        for agent in subagents {
            if !agent.isFinished {
                running.append(agent)
            } else if agent.changedAt >= turnStart {
                recent.append(agent)
            } else {
                earlier.append(agent)
            }
        }
        recent.sort { $0.changedAt < $1.changedAt }
        earlier.sort { $0.changedAt < $1.changedAt }
    }

    /// `subagents` grouped by the turn of `items`, the items of their conversation (`Conversation.subagents`).
    public init(subagents: [Subagent], items: [ConversationItem]) {
        let turnStart = items.lastIndex { item in
            switch item.content {
            case .userPrompt, .slashCommand: true
            default: false
            }
        } ?? 0
        self.init(subagents: subagents, turnStart: turnStart)
    }

    public var isEmpty: Bool { running.isEmpty && recent.isEmpty && earlier.isEmpty }
}
