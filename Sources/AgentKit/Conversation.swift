import Foundation
import HerdrKit

/// One item of an agent conversation, in the shape every agent integration produces.
///
/// Claude Code transcript entries and Codex thread items map onto the same cases (mapping table in
/// `docs/architecture.md`, section Agent Integrations).
public struct ConversationItem: Identifiable, Sendable, Hashable, Codable {
    public enum Content: Sendable, Hashable, Codable {
        case userPrompt(UserPrompt)
        /// Slash command typed by the user.
        case slashCommand(SlashCommand)
        /// Output of a local slash command, with terminal styles.
        case commandOutput(StyledText)
        /// Assistant text, Markdown.
        case assistantText(String)
        case reasoning(Reasoning)
        case tool(ToolUse)
        /// Plan the agent proposed, Markdown (Codex `plan` item; Claude Code proposes plans through a tool call).
        case plan(String)
        /// Context compacted; `summary` is the compact summary when the agent records one.
        case compaction(summary: String?, whileIdle: Bool? = nil)
        case turnEnded(TurnEnd)
        /// Interruption, API error or harness message.
        case notice(Notice)
    }

    /// Stable across reloads and live updates: the same item keeps its id from its first delta to its last record.
    public var id: String
    public var timestamp: Date?
    public var content: Content
    /// Model that produced an assistant item; nil for user and harness items.
    public var model: String?
    /// Turn totals on a closing reply when the transcript omits the turn end.
    public var usage: TurnUsage?
    /// Assistant text still streaming, shown as the live reply below the turn instead of inside it.
    /// The integration ends the state in one of two ways: it removes the item once the final item arrives under a
    /// different id (Claude Code live stream, matched to the transcript by text), or it upserts the final item under
    /// the same id with `isProvisional` false (agents with stable item ids).
    public var isProvisional: Bool
    /// Assistant text the agent declared the final answer of its turn (Codex `phase: final_answer`): the turn shows it
    /// as its reply, whatever items follow it and also while the turn still runs. False where the agent declares none.
    public var isFinalAnswer: Bool

    public init(
        id: String, timestamp: Date? = nil, content: Content, model: String? = nil, isProvisional: Bool = false,
        isFinalAnswer: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.content = content
        self.model = model
        self.isProvisional = isProvisional
        self.isFinalAnswer = isFinalAnswer
    }
}

/// Reasoning of the model. Claude Code records only the duration; Codex records summary and raw text.
public struct Reasoning: Sendable, Hashable, Codable {
    /// Reasoning summary, Markdown; empty when the agent records none.
    public var summary: String
    /// Raw reasoning text; empty when the agent records none.
    public var text: String
    public var durationMilliseconds: Int?

    public init(summary: String = "", text: String = "", durationMilliseconds: Int? = nil) {
        self.summary = summary
        self.text = text
        self.durationMilliseconds = durationMilliseconds
    }
}

/// End of a turn.
public struct TurnEnd: Sendable, Hashable, Codable {
    public enum Outcome: Sendable, Hashable, Codable {
        case completed
        /// The user stopped the turn.
        case interrupted
        /// The turn failed; the reason follows as a `Notice` item.
        case failed
    }

    public var usage: TurnUsage?
    public var outcome: Outcome
    /// Length of the turn; nil when the agent reports none.
    public var durationMilliseconds: Int?
    /// Background subagents still running when the turn ended; the agent waits for them before it returns to the
    /// prompt (Claude Code). Always 0 for agents without background subagents.
    public var pendingBackgroundAgents: Int

    public init(
        outcome: Outcome = .completed, durationMilliseconds: Int? = nil, pendingBackgroundAgents: Int = 0,
        usage: TurnUsage? = nil
    ) {
        self.usage = usage
        self.outcome = outcome
        self.durationMilliseconds = durationMilliseconds
        self.pendingBackgroundAgents = pendingBackgroundAgents
    }
}

/// A tool the agent ran, with its outcome once known.
public struct ToolUse: Sendable, Hashable, Codable {
    public enum Status: Sendable, Hashable, Codable {
        case running
        case completed
        case failed
        /// The user denied the approval request of the tool.
        case declined
        /// The turn stopped while the tool ran.
        case interrupted

        public var isFinished: Bool { self != .running }
    }

    /// Id the agent gives the call (Claude Code `tool_use.id`, Codex item id); unique within the conversation.
    public var id: String
    /// Tool name as the agent reports it (`Bash`, `Read`, `commandExecution`, `server.tool` for MCP); shown for `other`.
    public var name: String
    public var kind: ToolKind
    /// One-line description of the input (command, file path, query, ...).
    public var summary: String
    /// Raw input for detail views; `.object([:])` when the agent reports typed fields only.
    public var input: JSONValue
    public var status: Status
    /// A live terminal can also be classified as a read, search, or directory listing.
    public var terminal: TerminalActivity?

    public struct TerminalActivity: Sendable, Hashable, Codable {
        public let started: Date
        public var lastPoll: Date?

        public init(started: Date) { self.started = started }
    }

    /// Text output; nil while none arrived. Live output grows through `ConversationUpdate.appendText`.
    public var output: String?

    public init(
        id: String, name: String, kind: ToolKind, summary: String = "", input: JSONValue = .object([:]),
        status: Status = .running, output: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.summary = summary
        self.input = input
        self.status = status
        self.output = output
    }

    public var isRunning: Bool { status == .running }
    public var hasFailed: Bool { status == .failed }
}

/// What a tool does, for grouping and summaries. The UI branches on kind, never on tool name or agent.
public enum ToolKind: Sendable, Hashable, Codable {
    case command(CommandRun)
    case read(paths: [String])
    /// Content search (`Grep`, Codex search command action).
    case search(query: String?, path: String?)
    /// Directory listing or file name search (`Glob`, `LS`, Codex `listFiles`).
    case list(path: String?)
    case edit([FileChange])
    case webSearch(query: String)
    case webFetch(url: String)
    case mcp(server: String, tool: String)
    case subagent(SubagentCall)
    /// The agent asked the user (`AskUserQuestion`); the pending request arrives as `AgentRequest`.
    case question
    /// The agent proposed a plan for approval (`ExitPlanMode`).
    case plan
    /// The agent updated its task list (`TodoWrite`).
    case taskList
    /// The agent loaded a skill (`Skill`).
    case skill(name: String?)
    /// The agent read the output of a background shell or stopped one (`BashOutput`, `KillShell`); `taskID` matches
    /// `BackgroundShell.taskID` when known.
    case backgroundShell(taskID: String?)
    case other
}

/// A shell command run by a tool.
public struct CommandRun: Sendable, Hashable, Codable {
    public var command: String
    public var cwd: String?
    /// The command was started in the background, or moved there after a timeout.
    public var runsInBackground: Bool
    /// Id of the background task, once known; matches `BackgroundShell.taskID`.
    public var backgroundTaskID: String?
    public var exitCode: Int?
    public var durationMilliseconds: Int?

    public init(
        command: String, cwd: String? = nil, runsInBackground: Bool = false, backgroundTaskID: String? = nil,
        exitCode: Int? = nil, durationMilliseconds: Int? = nil
    ) {
        self.command = command
        self.cwd = cwd
        self.runsInBackground = runsInBackground
        self.backgroundTaskID = backgroundTaskID
        self.exitCode = exitCode
        self.durationMilliseconds = durationMilliseconds
    }
}

/// One file a tool changes.
public struct FileChange: Sendable, Hashable, Codable {
    public enum Operation: Sendable, Hashable, Codable {
        case add
        case delete
        /// `movedTo` names the new path of a rename.
        case update(movedTo: String?)
    }

    public enum Patch: Sendable, Hashable, Codable {
        /// Unified diff (Codex `fileChange`).
        case unifiedDiff(String)
        /// Text replaced (Claude Code `Edit`, `MultiEdit`).
        case replace(old: String, new: String)
        /// Whole content of a file: the new content (Claude Code `Write`, Codex added file), or the removed content
        /// when the operation is `delete` (Codex deleted file). A trailing newline ends the last line.
        case write(String)
        /// New source of one notebook cell (Claude Code `NotebookEdit`).
        case notebookCell(String)
        case none
    }

    public var path: String
    public var operation: Operation
    public var patch: Patch

    public init(path: String, operation: Operation = .update(movedTo: nil), patch: Patch = .none) {
        self.path = path
        self.operation = operation
        self.patch = patch
    }
}

/// A subagent started by a tool (Claude Code `Task`/`Agent`, Codex `subAgentActivity` `started` or
/// `collabAgentToolCall` `spawnAgent`).
public struct SubagentCall: Sendable, Hashable, Codable {
    public var agentType: String?
    public var description: String?
    public var prompt: String?
    public var model: String?
    public var runsInBackground: Bool
    /// Id of the subagent conversation (Claude Code `agentId`, Codex receiver thread id); nil until the agent reports
    /// it. `AgentSession.subagentConversation` takes it.
    public var agentID: String?
    /// Totals of a finished foreground run.
    public var usage: SubagentUsage?

    public init(
        agentType: String? = nil, description: String? = nil, prompt: String? = nil, model: String? = nil,
        runsInBackground: Bool = false, agentID: String? = nil, usage: SubagentUsage? = nil
    ) {
        self.agentType = agentType
        self.description = description
        self.prompt = prompt
        self.model = model
        self.runsInBackground = runsInBackground
        self.agentID = agentID
        self.usage = usage
    }
}

/// A compaction in progress.
public struct Compacting: Sendable, Hashable, Codable {
    public var trigger: CompactionTrigger?
    public var started: Date

    public init(trigger: CompactionTrigger?, started: Date) {
        self.trigger = trigger
        self.started = started
    }
}

/// A prompt waiting in the queue the agent keeps while a turn runs (capability `queuedPrompts`), for agents that list
/// their queue (Codex `thread/queue/list`).
public struct QueuedPrompt: Sendable, Hashable, Identifiable, Codable {
    /// Id of the entry in the agent queue.
    public var id: String
    public var text: String
    /// Id the app sent with the prompt (`PromptSubmission.clientID`); the prompt item that the queue starts carries
    /// the same id (`UserPrompt.clientID`). Nil for entries queued without one.
    public var clientID: String?
    /// Images and other files the entry carries besides its text.
    public var fileCount: Int
    /// Local queues retain the original attachments for editing after the chat view closes.
    public var files: [URL]?

    public init(id: String, text: String, clientID: String? = nil, fileCount: Int = 0, files: [URL]? = nil) {
        self.files = files
        self.id = id
        self.text = text
        self.clientID = clientID
        self.fileCount = files?.count ?? fileCount
    }
}

/// Change to a `Conversation`, as `AgentSession.conversation()` delivers it.
public enum ConversationUpdate: Sendable, Hashable, Codable {
    /// Text that grows by live deltas.
    public enum TextPart: Sendable, Hashable, Codable {
        case assistantText
        case reasoningSummary
        case reasoningText
        case toolOutput
        case plan
    }

    /// Replaces items and state; `isComplete` is false while older history still loads.
    case reset([ConversationItem], isComplete: Bool)
    /// Replaces each item with the same id in place; appends the others in order.
    case upsert([ConversationItem])
    /// Removes the items with these ids (rewind, rollback).
    case remove(Set<String>)
    /// Appends `text` to `part` of the item `itemID`: a live delta. Dropped when no item has that id or the part does
    /// not fit its content.
    case appendText(itemID: String, part: TextPart, text: String)
    /// Session title; nil clears it.
    case title(String?)
    /// Every subagent of the session, replacing the previous list.
    case subagents([Subagent])
    /// Every background shell of the session, replacing the previous list.
    case backgroundShells([BackgroundShell])
    /// Compaction in progress, or nil once none runs.
    case compacting(Compacting?)
    /// Every prompt in the agent queue, oldest first, replacing the previous list.
    case queuedPrompts([QueuedPrompt])
}

/// A conversation assembled from `ConversationUpdate`s. Pure value type.
///
/// Contract:
/// - `apply` is total and deterministic; applying `.upsert` with items already present leaves an equal value.
/// - Item order is first-appearance order; an upsert never moves an item.
/// - `isComplete` is false until a `.reset` with `isComplete: true` arrives.
public struct Conversation: Sendable, Hashable, Codable {
    public private(set) var items: [ConversationItem] = []

    /// The most recently started or polled terminal in the open turn, including polls of background shells.
    public var activeTerminal: (command: String, activity: ToolUse.TerminalActivity)? {
        var latest: (String, ToolUse.TerminalActivity)?
        for item in items.reversed() {
            if case .turnEnded = item.content { break }
            guard case let .tool(tool) = item.content, tool.status == .running, let activity = tool.terminal else { continue }
            if let (_, other) = latest, (other.lastPoll ?? other.started) >= (activity.lastPoll ?? activity.started) { continue }
            latest = (tool.summary, activity)
        }
        for shell in backgroundShells where shell.isRunning {
            guard let position = index[shell.entryID], case let .tool(tool) = items[position].content,
                  let activity = tool.terminal, let poll = activity.lastPoll else { continue }
            if let (_, other) = latest, (other.lastPoll ?? other.started) >= poll { continue }
            latest = (tool.summary, activity)
        }
        return latest
    }

    public private(set) var isComplete = false
    public private(set) var title: String?
    public private(set) var subagents: [Subagent] = []
    public private(set) var backgroundShells: [BackgroundShell] = []
    public private(set) var compacting: Compacting?
    /// Prompts in the agent queue, oldest first; empty for agents that do not list their queue.
    public private(set) var queuedPrompts: [QueuedPrompt] = []
    private var index: [String: Int] = [:]

    public init() {}

    private enum CodingKeys: CodingKey {
        case items, isComplete, title, subagents, backgroundShells, compacting, queuedPrompts
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            items: try values.decode([ConversationItem].self, forKey: .items),
            isComplete: try values.decode(Bool.self, forKey: .isComplete)
        )
        title = try values.decodeIfPresent(String.self, forKey: .title)
        subagents = try values.decode([Subagent].self, forKey: .subagents)
        backgroundShells = try values.decode([BackgroundShell].self, forKey: .backgroundShells)
        compacting = try values.decodeIfPresent(Compacting.self, forKey: .compacting)
        queuedPrompts = try values.decodeIfPresent([QueuedPrompt].self, forKey: .queuedPrompts) ?? []
    }

    public init(items: [ConversationItem], isComplete: Bool = true) {
        apply(.reset(items, isComplete: isComplete))
    }

    package func containsItem(id: String) -> Bool { index[id] != nil }

    public mutating func apply(_ update: ConversationUpdate) {
        switch update {
        case let .reset(items, isComplete):
            self.items = []
            index = [:]
            upsert(items)
            self.isComplete = isComplete
        case let .upsert(items):
            upsert(items)
        case let .remove(ids):
            items.removeAll { ids.contains($0.id) }
            reindex()
        case let .appendText(id, part, text):
            guard let position = index[id], let content = Self.appending(text, to: part, of: items[position].content) else { return }
            items[position].content = content
        case let .title(title):
            self.title = title
        case let .subagents(subagents):
            self.subagents = subagents
        case let .backgroundShells(shells):
            backgroundShells = shells
        case let .compacting(compacting):
            self.compacting = compacting
        case let .queuedPrompts(prompts):
            queuedPrompts = prompts
        }
    }

    public mutating func apply(_ updates: [ConversationUpdate]) {
        for update in updates { apply(update) }
    }

    private mutating func upsert(_ new: [ConversationItem]) {
        for item in new {
            if let position = index[item.id] {
                items[position] = item
            } else {
                index[item.id] = items.count
                items.append(item)
            }
        }
    }

    private mutating func reindex() {
        index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
    }

    private static func appending(
        _ text: String, to part: ConversationUpdate.TextPart, of content: ConversationItem.Content
    ) -> ConversationItem.Content? {
        switch (part, content) {
        case let (.assistantText, .assistantText(current)):
            return .assistantText(current + text)
        case let (.plan, .plan(current)):
            return .plan(current + text)
        case var (.reasoningSummary, .reasoning(reasoning)):
            reasoning.summary += text
            return .reasoning(reasoning)
        case var (.reasoningText, .reasoning(reasoning)):
            reasoning.text += text
            return .reasoning(reasoning)
        case var (.toolOutput, .tool(tool)):
            tool.output = (tool.output ?? "") + text
            return .tool(tool)
        default:
            return nil
        }
    }
}
