import AgentKit
import Foundation
import HerdrKit
import PerfKit

/// Outcome of a tool call, from the `tool_result` block in the following user record.
public struct ToolResult: Sendable, Hashable {
    /// Text content; non-text blocks are omitted.
    public var content: String
    public var isError: Bool
    /// `agentId` of the subagent this call started (from `toolUseResult`); its transcript is
    /// `TranscriptID(session:subagent:)`. Asynchronous agents report it as soon as they launch.
    public var subagentID: String?
    /// The subagent runs in the background (`toolUseResult.status` `async_launched`); this result only confirms the
    /// launch, a `TaskNotification` reports the end.
    public var subagentLaunchedAsync: Bool
    /// Totals of a foreground subagent run (`toolUseResult` `totalTokens`, `totalToolUseCount`, `totalDurationMs`).
    public var subagentUsage: SubagentUsage?
    /// Task id of a shell command that runs in the background (`toolUseResult.backgroundTaskId`): started with
    /// `run_in_background`, or moved to the background after its timeout.
    public var backgroundTaskID: String?

    public init(
        content: String, isError: Bool = false, subagentID: String? = nil, subagentLaunchedAsync: Bool = false,
        subagentUsage: SubagentUsage? = nil, backgroundTaskID: String? = nil
    ) {
        self.content = content
        self.isError = isError
        self.subagentID = subagentID
        self.subagentLaunchedAsync = subagentLaunchedAsync
        self.subagentUsage = subagentUsage
        self.backgroundTaskID = backgroundTaskID
    }
}

/// Subagent started by a `Task`/`Agent` tool call.
public struct SubagentInvocation: Sendable, Hashable {
    public var agentType: String?
    public var description: String?
    public var prompt: String?
    /// Input `run_in_background` (Claude Code writes the string `"true"` as well as a Boolean).
    public var runsInBackground: Bool

    public init(agentType: String? = nil, description: String? = nil, prompt: String? = nil, runsInBackground: Bool = false) {
        self.agentType = agentType
        self.description = description
        self.prompt = prompt
        self.runsInBackground = runsInBackground
    }
}

/// A tool call with its result, once known.
public struct ToolCall: Sendable, Hashable {
    /// `tool_use.id`; the result refers to it as `tool_use_id`.
    public var id: String
    public var name: String
    public var input: JSONValue
    /// One-line description derived from the input (command, file path, question, ...).
    public var summary: String
    /// Nil while the tool runs; set when the matching `tool_result` arrives.
    public var result: ToolResult?
    /// Set for subagent tool calls.
    public var subagent: SubagentInvocation?

    public init(
        id: String, name: String, input: JSONValue = .object([:]), summary: String = "", result: ToolResult? = nil,
        subagent: SubagentInvocation? = nil
    ) {
        self.id = id
        self.name = name
        self.input = input
        self.summary = summary
        self.result = result
        self.subagent = subagent
    }
}

/// One item of a rendered conversation.
public struct TranscriptEntry: Identifiable, Sendable, Hashable {
    public enum Content: Sendable, Hashable {
        case userPrompt(UserPrompt)
        /// Slash command typed by the user, `name` with leading slash.
        case slashCommand(name: String, arguments: String)
        /// Output of a local slash command, with the terminal styles Claude Code recorded.
        case commandOutput(StyledText)
        /// Assistant text, Markdown.
        case assistantText(String)
        /// Thinking happened; Claude Code records no thinking text, only the duration.
        case thinking(durationMilliseconds: Int?)
        case toolCall(ToolCall)
        /// Context compacted; `summary` is the compact summary when recorded.
        case compactBoundary(summary: String?)
        /// Turn finished after this many milliseconds; `pendingBackgroundAgents` background agents still ran, so
        /// Claude Code waits for them before it returns to the prompt.
        case turnEnded(durationMilliseconds: Int, pendingBackgroundAgents: Int = 0)
        /// Interruption, API error or harness message.
        case notice(Notice)
    }

    /// Stable across re-parses: record `uuid`, plus `-<block index>` for block content.
    public var id: String
    public var timestamp: Date?
    public var content: Content
    /// Model that produced an assistant entry (`message.model`); nil for user and harness entries.
    public var model: String?
    var usage: ClaudeUsage?

    public init(id: String, timestamp: Date? = nil, content: Content, model: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.content = content
        self.model = model
    }
}

/// Parse result of one transcript line. A line yields zero or more records.
public enum TranscriptRecord: Sendable, Hashable {
    case entry(TranscriptEntry)
    /// Result for an earlier `ToolCall` with this `id`.
    case toolResult(toolUseID: String, ToolResult)
    case permissionMode(PermissionMode)
    /// AI-generated session title.
    case title(String)
    case pullRequest(PullRequestInfo)
    /// Title set by the user (`/rename`); wins over the AI title.
    case customTitle(String)
    /// Compact summary; fills the latest `compactBoundary` entry without summary, or is appended when none exists.
    /// The summary record follows its boundary after a few attachment records, without a direct parent link.
    case compactSummary(TranscriptEntry)
    /// Source files of the images pasted into the prompt entry `promptID`.
    case imageSources(promptID: String, paths: [String])
    /// Model and effort of an assistant message.
    case modelUsed(model: String, effort: Effort?)
    /// Context size after an assistant message: input, cache creation, cache read and output tokens of its API usage.
    /// The figure Claude Code reports as the token total of a subagent run.
    case contextTokens(Int)
    /// A background task (subagent or shell command) stopped.
    case taskNotification(TaskNotification)
    /// The user stopped every running background subagent.
    case agentsKilled(AgentsKilled)
}

/// A conversation assembled from `TranscriptRecord`s: entries in file order, tool results paired into their calls,
/// latest session metadata.
/// Built from `TranscriptLine`s, it holds only the conversation branch Claude Code continues after a rewind.
/// Value type; `apply` is pure and idempotent for entries already present (same `id` replaces in place).
public struct Transcript: Sendable, Hashable {
    public private(set) var entries: [TranscriptEntry] = []
    public private(set) var permissionMode: PermissionMode?
    /// Custom title when set, otherwise the latest AI title.
    public var title: String? { customTitle ?? aiTitle }
    public private(set) var pullRequest: PullRequestInfo?
    private var aiTitle: String?
    private var customTitle: String?
    public private(set) var model: String?
    public private(set) var effort: Effort?
    /// Background task notifications in file order, one per record `id`; `entryCount` places each among `entries`.
    public private(set) var taskNotifications: [TaskNotification] = []
    private var notificationIndex: [String: Int] = [:]
    /// `agents_killed` records in file order, one per record `id`; `entryCount` places each among `entries`.
    public private(set) var agentKills: [AgentsKilled] = []
    private var indexByID: [String: Int] = [:]
    private var toolCallIndex: [String: Int] = [:]
    /// Compact summary record id to the boundary entry it filled.
    private var summaryIndex: [String: Int] = [:]
    /// Results seen before their call (not expected in Claude Code transcripts; kept so order does not matter).
    private var pendingResults: [String: ToolResult] = [:]

    private var branch = TranscriptBranch()
    /// Lines with records, in file order.
    private var lines: [StoredLine] = []
    /// Branch indices of the nodes of `lines`.
    private var storedNodes: Set<Int> = []
    /// `rewind(before:)` hides entries until the next line with a node.
    private var rewound = false

    private struct StoredLine: Sendable, Hashable {
        /// Branch index of the node; nil for a line without node.
        var node: Int?
        var records: [TranscriptRecord]
    }

    public init(records: [TranscriptRecord] = []) {
        apply(records)
    }

    public init(lines: [TranscriptLine]) {
        apply(lines)
    }

    /// Applies one element of a `TranscriptSource`: a snapshot replaces the whole content (also a rewind) with the
    /// content built from its lines; appended lines apply as `apply(_ lines:)`.
    public mutating func apply(_ update: TranscriptUpdate) {
        switch update {
        case let .snapshot(lines, _): self = Transcript(lines: lines)
        case let .appended(lines): apply(lines)
        }
    }

    /// Applies appended transcript lines, keeping only the branch Claude Code continues (`TranscriptBranch`).
    /// Lines without node always apply; a line whose node was appended before (file re-read) is skipped.
    /// When a line applied earlier leaves the branch or an earlier line joins it (rewind), the content is rebuilt from
    /// the stored lines; otherwise only the new lines apply.
    public mutating func apply(_ lines: [TranscriptLine]) {
        let interval = Perf.begin("transcript.apply", .transcript)
        defer { Perf.end(interval, units: lines.count) }
        let known = branch.count
        let update = branch.append(lines.compactMap(\.node))
        var indices = update.indices.makeIterator()
        var appended: [StoredLine] = []
        for line in lines {
            var node: Int?
            if line.node != nil, let index = indices.next() {
                guard index >= known, !storedNodes.contains(index) else { continue }
                node = index
            }
            guard !line.records.isEmpty else { continue }
            appended.append(StoredLine(node: node, records: line.records))
            if let node { storedNodes.insert(node) }
        }
        self.lines += appended
        if update.changed.contains(where: storedNodes.contains) || (rewound && !update.indices.isEmpty) {
            rebuild()
        } else {
            for line in appended where line.node.map(branch.isActive) ?? true { apply(line.records) }
        }
    }

    /// Hides the entry `entryID` and every later entry until a line with a node is applied.
    /// A rewind in Claude Code (Restore conversation) writes nothing: the abandoned branch leaves the transcript only
    /// when the next prompt records its new parent. Unknown `entryID`: no effect.
    public mutating func rewind(before entryID: String) {
        guard let index = indexByID[entryID] else { return }
        rewound = true
        for entry in entries[index...] { indexByID[entry.id] = nil }
        entries.removeSubrange(index...)
        taskNotifications.removeAll { $0.entryCount > index }
        notificationIndex = Dictionary(uniqueKeysWithValues: taskNotifications.enumerated().map { ($1.id, $0) })
        agentKills.removeAll { $0.entryCount > index }
        toolCallIndex = toolCallIndex.filter { $0.value < index }
        summaryIndex = summaryIndex.filter { $0.value < index }
    }

    /// Replays the stored lines of the branch onto empty content.
    private mutating func rebuild() {
        var fresh = Transcript()
        fresh.branch = branch
        fresh.lines = lines
        fresh.storedNodes = storedNodes
        for line in lines where line.node.map(branch.isActive) ?? true { fresh.apply(line.records) }
        self = fresh
    }

    public mutating func apply(_ records: [TranscriptRecord]) {
        for record in records { apply(record) }
    }

    public mutating func apply(_ record: TranscriptRecord) {
        _ = applyRecord(record)
    }

    // A record can replace an earlier entry, but only line-level branch changes can reorder or remove entries.
    package mutating func applyTrackingEntries(_ records: [TranscriptRecord]) -> [Int] {
        var touched = Set<Int>()
        for record in records {
            if let index = applyRecord(record) { touched.insert(index) }
        }
        return touched.sorted()
    }

    private mutating func applyRecord(_ record: TranscriptRecord) -> Int? {
        switch record {
        case var .entry(entry):
            if case var .toolCall(call) = entry.content, let result = pendingResults.removeValue(forKey: call.id) {
                call.result = result
                entry.content = .toolCall(call)
            }
            if let index = indexByID[entry.id] {
                entries[index] = entry
            } else {
                indexByID[entry.id] = entries.count
                entries.append(entry)
            }
            if case let .toolCall(call) = entry.content { toolCallIndex[call.id] = indexByID[entry.id] }
            return indexByID[entry.id]
        case let .toolResult(id, result):
            guard let index = toolCallIndex[id], case var .toolCall(call) = entries[index].content else {
                pendingResults[id] = result
                return nil
            }
            call.result = result
            entries[index].content = .toolCall(call)
            return index
        case let .permissionMode(mode):
            permissionMode = mode
        case let .pullRequest(link):
            pullRequest = link
        case let .title(text):
            aiTitle = text
        case let .customTitle(text):
            customTitle = text
        case let .compactSummary(summary):
            if let index = summaryIndex[summary.id] ?? entries.lastIndex(where: { $0.content == .compactBoundary(summary: nil) }) {
                entries[index].content = summary.content
                summaryIndex[summary.id] = index
                return index
            }
            return applyRecord(.entry(summary))
        case let .imageSources(promptID, paths):
            guard let index = indexByID[promptID], case var .userPrompt(prompt) = entries[index].content else { return nil }
            prompt.imagePaths += paths.filter { !prompt.imagePaths.contains($0) }
            entries[index].content = .userPrompt(prompt)
            return index
        case let .modelUsed(model, effort):
            self.model = model
            if let effort { self.effort = effort }
        case .contextTokens:
            // The statusline reports the context of the session; only subagent activity reads this record.
            break
        case var .taskNotification(notification):
            if let index = notificationIndex[notification.id] {
                notification.entryCount = taskNotifications[index].entryCount
                taskNotifications[index] = notification
            } else {
                notification.entryCount = entries.count
                notificationIndex[notification.id] = taskNotifications.count
                taskNotifications.append(notification)
            }
        case var .agentsKilled(kill):
            guard !agentKills.contains(where: { $0.id == kill.id }) else { return nil }
            kill.entryCount = entries.count
            agentKills.append(kill)
        }
        return nil
    }
}
