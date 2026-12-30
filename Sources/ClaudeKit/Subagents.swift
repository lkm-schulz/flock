import AgentKit
import Foundation
import HerdrKit

/// End of a background task (subagent or shell command), from a `<task-notification>` message that Claude Code
/// queues into the parent conversation. The same task notifies again after each resumed run.
public struct TaskNotification: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable {
        case completed, failed, killed, stopped
    }

    /// Record `uuid`.
    public var id: String
    /// `<task-id>`: the `agentId` of a subagent, or the id of a background shell command.
    public var taskID: String
    /// Further `<task-id>`s: a notification about tasks orphaned by the previous Claude Code process names each of
    /// them, the first in `taskID`. Internal `__orphan_summary__` markers are dropped.
    public var otherTaskIDs: [String]
    /// `<tool-use-id>` of the call that started the task; missing in some notifications.
    public var toolUseID: String?
    /// `<output-file>`: output of the task.
    public var outputFile: String?
    /// Nil for a status this version does not know.
    public var status: Status?
    /// `<summary>`, such as `Agent "Review" finished`.
    public var summary: String
    public var usage: SubagentUsage?
    public var timestamp: Date?
    /// Number of transcript entries before this notification; set by `Transcript.apply`.
    public var entryCount: Int

    public init(
        id: String, taskID: String, otherTaskIDs: [String] = [], toolUseID: String? = nil, outputFile: String? = nil,
        status: Status?, summary: String = "", usage: SubagentUsage? = nil, timestamp: Date? = nil, entryCount: Int = 0
    ) {
        self.id = id
        self.taskID = taskID
        self.otherTaskIDs = otherTaskIDs
        self.toolUseID = toolUseID
        self.outputFile = outputFile
        self.status = status
        self.summary = summary
        self.usage = usage
        self.timestamp = timestamp
        self.entryCount = entryCount
    }

    /// Parses the `<task-notification>` message `text`; nil for other text and for notifications without a task id
    /// (artifact watches and other harness events use the same tag).
    init?(text: String, id: String, timestamp: Date?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<task-notification>"),
              let taskID = TranscriptParser.tagContent("task-id", in: trimmed), !taskID.isEmpty else { return nil }
        func tag(_ name: String) -> String? { TranscriptParser.tagContent(name, in: trimmed) }
        // The report in `<result>` precedes `<usage>` and may quote any text, so usage is read from the end.
        let usageText = trimmed.range(of: "<usage>", options: .backwards).map { String(trimmed[$0.lowerBound...]) }
        let usage = usageText.map { text in
            SubagentUsage(
                tokens: (TranscriptParser.tagContent("subagent_tokens", in: text) ?? TranscriptParser.tagContent("total_tokens", in: text))
                    .flatMap { Int($0) },
                toolUses: TranscriptParser.tagContent("tool_uses", in: text).flatMap { Int($0) },
                durationMilliseconds: TranscriptParser.tagContent("duration_ms", in: text).flatMap { Int($0) }
            )
        }
        let others = TranscriptParser.allTagContents("task-id", in: trimmed).dropFirst()
            .filter { !$0.isEmpty && !$0.hasPrefix("__orphan_summary") }
        self.init(
            id: id, taskID: taskID, otherTaskIDs: Array(others), toolUseID: tag("tool-use-id"),
            outputFile: tag("output-file").map(Self.unescaped), status: tag("status").flatMap(Status.init(rawValue:)),
            summary: Self.unescaped(tag("summary") ?? ""), usage: usage?.isEmpty == false ? usage : nil, timestamp: timestamp
        )
    }

    /// Claude Code escapes `&`, `<` and `>` inside tag values.
    static func unescaped(_ text: String) -> String {
        text.replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&quot;", with: "\"")
            .replacing("&#39;", with: "'").replacing("&amp;", with: "&")
    }
}

/// The user stopped every running background subagent at once (Ctrl+C at the prompt), from a `system` record with
/// subtype `agents_killed`. Claude Code writes no `TaskNotification` for the subagents stopped this way.
public struct AgentsKilled: Sendable, Hashable {
    /// Record `uuid`.
    public var id: String
    public var timestamp: Date?
    /// Number of transcript entries before this record; set by `Transcript.apply`.
    public var entryCount: Int

    public init(id: String, timestamp: Date? = nil, entryCount: Int = 0) {
        self.id = id
        self.timestamp = timestamp
        self.entryCount = entryCount
    }
}

/// Derives the subagents of a session from its parent transcript. Pure.
///
/// Rules:
/// - Every `Task`/`Agent` call is one subagent, started at the call timestamp.
/// - Foreground call: running until its result; an error result is `failed`, or `stopped` when the user interrupted.
/// - Background call (`run_in_background`, or a result reporting an asynchronous launch): running until a
///   `TaskNotification` names it by `toolUseID`, else by `taskID` = `agentId`; the latest notification sets the
///   state (`killed`, `stopped` and unknown statuses read as `stopped`). A failed launch is `failed`.
/// - A `SendMessage` call to the `agentId` of a finished subagent, without error result, resumes it: running again
///   from that call, until the next notification.
/// - An `AgentsKilled` record stops every background subagent running at that point (`stopped`).
/// - Notifications for other tasks (shell commands) are ignored.
public enum SubagentTracker {
    public static func subagents(in transcript: Transcript) -> [Subagent] {
        var agents: [Subagent] = []
        var indexByCall: [String: Int] = [:]
        let notifications = transcript.taskNotifications.sorted { $0.entryCount < $1.entryCount }
        var nextNotification = 0
        var nextKill = 0

        func apply(_ notification: TaskNotification) {
            let index = notification.toolUseID.flatMap { indexByCall[$0] }
                ?? agents.firstIndex { $0.agentID != nil && $0.agentID == notification.taskID }
            guard let index else { return }
            var agent = agents[index]
            agent.state = switch notification.status {
            case .completed: .completed
            case .failed: .failed
            case .killed, .stopped, nil: .stopped
            }
            agent.usage = notification.usage ?? agent.usage
            if let duration = notification.usage?.durationMilliseconds {
                agent.durationMilliseconds = duration
            } else if let started = agent.started, let ended = notification.timestamp {
                agent.durationMilliseconds = max(0, Int(ended.timeIntervalSince(started) * 1000))
            } else {
                agent.durationMilliseconds = nil
            }
            agent.detail = agent.state == .completed ? nil : reason(notification.summary)
            agent.changedAt = notification.entryCount
            agents[index] = agent
        }

        func stop(_ kill: AgentsKilled) {
            for index in agents.indices where agents[index].isBackground && agents[index].state == .running {
                agents[index].state = .stopped
                agents[index].durationMilliseconds = agents[index].started.flatMap { started in
                    kill.timestamp.map { max(0, Int($0.timeIntervalSince(started) * 1000)) }
                }
                // Wording of the notification Claude Code writes when the user stops a single subagent.
                agents[index].detail = "was stopped by user"
                agents[index].changedAt = kill.entryCount
            }
        }

        /// Applies the notifications and kills recorded before the entry at `position`. A notification and a kill
        /// between the same two entries commute: a kill changes running subagents only, and a notification ends one.
        func applyEvents(before position: Int) {
            while nextNotification < notifications.count, notifications[nextNotification].entryCount <= position {
                apply(notifications[nextNotification])
                nextNotification += 1
            }
            while nextKill < transcript.agentKills.count, transcript.agentKills[nextKill].entryCount <= position {
                stop(transcript.agentKills[nextKill])
                nextKill += 1
            }
        }

        for (position, entry) in transcript.entries.enumerated() {
            applyEvents(before: position)
            guard case let .toolCall(call) = entry.content else { continue }
            if let invocation = call.subagent {
                indexByCall[call.id] = agents.count
                agents.append(subagent(call, invocation, entry: entry, position: position))
            } else if call.name == "SendMessage", call.result?.isError != true,
                      let target = call.input["to"]?.stringValue,
                      let index = agents.firstIndex(where: { $0.agentID == target }), agents[index].isFinished {
                agents[index].state = .running
                agents[index].started = entry.timestamp
                agents[index].durationMilliseconds = nil
                agents[index].usage = nil
                agents[index].detail = nil
                agents[index].changedAt = position
            }
        }
        applyEvents(before: transcript.entries.count)
        return agents
    }

    /// `subagents(in:)` grouped for display, by the turn of the transcript (`SubagentList(subagents:items:)`).
    public static func list(_ transcript: Transcript) -> SubagentList {
        SubagentList(subagents: subagents(in: transcript), items: ClaudeConversation.items(transcript.entries))
    }

    /// Summary without the leading `Agent "<description>" ` that repeats the description: `was stopped by Claude`.
    static func reason(_ summary: String) -> String {
        let prefix = "Agent \""
        guard summary.hasPrefix(prefix),
              let close = summary[summary.index(summary.startIndex, offsetBy: prefix.count)...].firstIndex(of: "\"")
        else { return summary }
        let rest = summary[summary.index(after: close)...].drop { $0 == " " }
        return rest.isEmpty ? summary : String(rest)
    }

    private static func subagent(_ call: ToolCall, _ invocation: SubagentInvocation, entry: TranscriptEntry, position: Int) -> Subagent {
        let result = call.result
        let background = invocation.runsInBackground || result?.subagentLaunchedAsync == true
        var agent = Subagent(
            id: call.id, entryID: entry.id, agentID: result?.subagentID, agentType: invocation.agentType,
            description: invocation.description ?? call.summary, isBackground: background, state: .running,
            started: entry.timestamp, changedAt: position
        )
        guard let result else { return agent }
        if result.isError {
            let reason = result.content.split(separator: "\n").first.map(String.init) ?? ""
            agent.state = reason.hasPrefix("[Request interrupted") ? .stopped : .failed
            agent.detail = reason
        } else if !background {
            agent.state = .completed
            agent.usage = result.subagentUsage
            agent.durationMilliseconds = result.subagentUsage?.durationMilliseconds
        }
        return agent
    }
}

/// Progress of one subagent, reduced from the records of its own transcript. Value type; `apply` is idempotent for
/// tool calls already counted.
public struct SubagentActivity: Sendable, Hashable {
    /// The latest tool call: tool name and one-line input summary.
    public struct Tool: Sendable, Hashable {
        public var name: String
        public var summary: String

        public init(name: String, summary: String) {
            self.name = name
            self.summary = summary
        }
    }

    /// Distinct tool calls so far.
    public var toolCount: Int { max(callIDs.count, presetCount) }
    public private(set) var lastTool: Tool?
    /// Context size after the latest assistant message (`TranscriptRecord.contextTokens`); nil before the first.
    public private(set) var contextTokens: Int?
    private var callIDs: Set<String> = []
    private var presetCount = 0

    public init() {}

    /// Activity with known values, for fakes and previews.
    public init(toolCount: Int, lastTool: Tool?, contextTokens: Int? = nil) {
        presetCount = toolCount
        self.lastTool = lastTool
        self.contextTokens = contextTokens
    }

    public mutating func apply(_ records: [TranscriptRecord]) {
        for record in records {
            switch record {
            case let .entry(entry):
                guard case let .toolCall(call) = entry.content else { continue }
                callIDs.insert(call.id)
                lastTool = Tool(name: call.name, summary: call.summary)
            case let .contextTokens(tokens):
                contextTokens = tokens
            default:
                continue
            }
        }
    }
}
