import AgentKit
import Foundation
import HerdrKit

/// Reads a Codex rollout JSONL file (`$CODEX_HOME/sessions/**/rollout-*-<thread>.jsonl`) incrementally. Pure.
///
/// Contract:
/// - `consume` takes the bytes appended since the previous call; a trailing partial line waits for the next call.
/// - Finished items come from `event_msg` `item_completed` (user and agent messages, reasoning, commands, MCP calls,
///   web searches, subagent activity and collab calls, mapped like their app-server items; a user message that answers
///   async questions carries them as `questionReplies`); other item types show as generic tools named after their
///   type. An agent message with `phase` `final_answer` is a final answer. `task_complete` and `turn_aborted` end
///   the turn.
/// - Subagents (`subagents`): from `SubAgentActivity` and `CollabAgentToolCall` items; the role from the `agent_type`
///   of the `spawn_agent` call, the report from the `FINAL_ANSWER` message the subagent sends this thread.
/// - A subagent rollout starts with the history it forked from: records after a `session_meta` of another thread and
///   before the end of the last forked turn start and end no turn here.
/// - `openTurn` is the id of the turn that `task_started` began and no turn end closed yet.
/// - Token counts and rate limits from `token_count` update `status`.
/// - Lines it does not know are skipped.
struct RolloutParser {
    private(set) var items: [ConversationItem] = []
    private(set) var status = SessionStatus()
    private(set) var cwd: String?
    private(set) var openTurn: String?
    private(set) var subagents = CodexSubagents()
    private var pending = Data()
    private var threadID: String?
    private var contextModel: String?
    /// Forked turns not ended yet; nil outside the forked history.
    private var forkedTurns: Set<String>?
    /// `agent_type` of `spawn_agent` calls by call id, the item id of the `started` activity.
    private var spawnRoles: [String: String] = [:]

    /// Items with the subagent state applied, and the subagents.
    var conversation: (items: [ConversationItem], subagents: [Subagent]) { subagents.apply(to: items) }

    /// The updates for the new lines; `.upsert` of new items.
    mutating func consume(_ data: Data) -> [ConversationItem] {
        pending.append(data)
        var added: [ConversationItem] = []
        var start = pending.startIndex
        // Dropping the consumed bytes once per call, not once per line, keeps a large file linear.
        while let newline = pending[start...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = pending[start..<newline]
            start = pending.index(after: newline)
            guard let value = try? JSONValue.parse(Data(line)) else { continue }
            if let item = handle(value) {
                items.append(item)
                added.append(item)
            }
        }
        pending.removeSubrange(pending.startIndex..<start)
        return added
    }

    // Codex v2 omits wait_agent from live subagent activity. Only the latest response item can
    // establish a wait: a result or any subsequent work invalidates the signal.
    static func waitingForSubagents(in data: Data, turnID: String) -> Bool {
        let newline = UInt8(ascii: "\n")
        guard data.last == newline else { return false }
        var end = data.endIndex - 1
        var foundWait = false
        let context = Data(#""turn_context""#.utf8)
        while end > data.startIndex {
            let start = data[..<end].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
            let line = data[start..<end]
            end = start - 1
            if foundWait, line.range(of: context) == nil { continue }
            guard let record = try? JSONValue.parse(Data(line)), let payload = record["payload"] else { return false }
            if foundWait {
                if record["type"] == "turn_context" { return payload["turn_id"]?.stringValue == turnID }
                continue
            }
            if record["type"] == "token_usage_record" || (record["type"] == "event_msg" && payload["type"] == "token_count") {
                continue
            }
            guard record["type"] == "response_item", payload["type"] == "function_call",
                  payload["namespace"] == "collaboration", payload["name"] == "wait_agent" else { return false }
            if let explicit = payload["internal_chat_message_metadata_passthrough"]?["turn_id"]?.stringValue {
                return explicit == turnID
            }
            foundWait = true
        }
        return false
    }

    private mutating func handle(_ line: JSONValue) -> ConversationItem? {
        let payload = line["payload"]
        let timestamp = line["timestamp"]?.stringValue.flatMap(Self.date)
        switch (line["type"]?.stringValue, payload?["type"]?.stringValue) {
        case ("session_meta", _):
            let id = payload?["id"]?.stringValue
            guard threadID == nil || id == threadID else {
                forkedTurns = []
                return nil
            }
            threadID = id
            cwd = payload?["cwd"]?.stringValue
            status.currentDirectory = cwd
            return nil
        case ("turn_context", _):
            SettingsMapper.updateModel(payload?["model"]?.stringValue, previous: &contextModel, in: &status)
            return nil
        case ("event_msg", "task_started"):
            guard let turn = payload?["turn_id"]?.stringValue else { return nil }
            if forkedTurns != nil {
                forkedTurns?.insert(turn)
                return nil
            }
            status.idleSince = nil
            openTurn = turn
            return nil
        case ("event_msg", "item_completed"):
            guard let item = payload?["item"], let id = item["id"]?.stringValue else { return nil }
            record(item, id: id, timestamp: timestamp)
            return ConversationItem(
                id: id, timestamp: timestamp, content: Self.content(item),
                isFinalAnswer: item["type"]?.stringValue == "AgentMessage" && item["phase"]?.stringValue == "final_answer"
            )
        case ("response_item", "function_call"):
            if payload?["name"]?.stringValue == "spawn_agent", let call = payload?["call_id"]?.stringValue,
               let arguments = payload?["arguments"]?.stringValue.flatMap({ try? JSONValue.parse(Data($0.utf8)) }),
               let role = arguments["agent_type"]?.stringValue {
                spawnRoles[call] = role
            }
            return nil
        case ("response_item", "agent_message"):
            if let author = payload?["author"]?.stringValue, author != payload?["recipient"]?.stringValue,
               let report = Self.finalAnswer(payload?["content"]) {
                subagents.reports[author] = report
            }
            return nil
        case ("event_msg", "token_count"):
            if let info = payload?["info"], info != .null { applyTokens(info) }
            return nil
        case ("event_msg", "task_complete"), ("event_msg", "turn_aborted"):
            guard let turnID = payload?["turn_id"]?.stringValue else { return nil }
            if forkedTurns?.remove(turnID) != nil {
                if forkedTurns?.isEmpty == true { forkedTurns = nil }
                return nil
            }
            if openTurn == turnID { openTurn = nil }
            if openTurn == nil { status.idleSince = timestamp }
            let aborted = payload?["type"]?.stringValue == "turn_aborted"
            return ConversationItem(
                id: "turnEnd:\(turnID)", timestamp: timestamp,
                content: .turnEnded(TurnEnd(
                    outcome: aborted ? .interrupted : .completed, durationMilliseconds: payload?["duration_ms"]?.intValue
                ))
            )
        default:
            return nil
        }
    }

    /// Keeps what the item says about subagents.
    private mutating func record(_ item: JSONValue, id: String, timestamp: Date?) {
        guard let wire = Self.wireItem(item, id: id) else { return }
        guard case let .subAgentActivity(activity) = wire.body else {
            subagents.record(wire)
            return
        }
        // Rollout items carry no times of their own; the record time dates the activity.
        subagents.record(.activity(activity, at: timestamp), itemID: id)
        if activity.kind == .started, let role = spawnRoles[id] {
            subagents.threads[activity.threadID, default: CodexSubagents.ThreadInfo()].role = role
        }
    }

    /// Text of a `FINAL_ANSWER` inter-agent message: what follows `Payload:`; nil for other messages and encrypted
    /// payloads.
    private static func finalAnswer(_ content: JSONValue?) -> String? {
        let text = (content?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
        guard text.hasPrefix("Message Type: FINAL_ANSWER\n"), let range = text.range(of: "Payload:\n") else { return nil }
        let payload = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return payload.isEmpty ? nil : payload
    }

    /// The app-server item a rollout item of these types stands for; nil for the others.
    static func wireItem(_ item: JSONValue, id: String) -> WireItem? {
        func string(_ key: String) -> String? { item[key]?.stringValue }
        let durationMs = item["duration"].flatMap { duration -> Int? in
            guard let secs = duration["secs"]?.intValue else { return nil }
            return secs * 1000 + (duration["nanos"]?.intValue ?? 0) / 1_000_000
        }
        let body: WireItem.Body
        switch string("type") {
        case "CommandExecution":
            // `command` is the argument vector; the shell script of `<shell> -lc <script>` is the command line.
            let argv = item["command"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let command = argv.count == 3 && argv[1].hasPrefix("-") ? argv[2] : argv.joined(separator: " ")
            let actions = (item["parsed_cmd"]?.arrayValue ?? []).map { action in
                WireCommandAction(
                    type: action["type"]?.stringValue == "list_files" ? "listFiles" : action["type"]?.stringValue ?? "unknown",
                    command: action["cmd"]?.stringValue, name: action["name"]?.stringValue, path: action["path"]?.stringValue,
                    query: action["query"]?.stringValue
                )
            }
            body = .commandExecution(WireItem.Command(
                command: command, cwd: string("cwd").map { $0.hasPrefix("file://") ? String($0.dropFirst(7)) : $0 },
                status: string("status") ?? "completed", commandActions: actions, aggregatedOutput: string("aggregated_output"),
                exitCode: item["exit_code"]?.intValue, durationMs: durationMs, source: string("source")
            ))
        case "McpToolCall":
            body = .mcpToolCall(WireItem.Mcp(
                server: string("server") ?? "", tool: string("tool") ?? "", status: string("status") ?? "completed",
                arguments: item["arguments"] ?? .object([:]), result: item["result"], errorMessage: item["error"]?["message"]?.stringValue
            ))
        case "SubAgentActivity":
            guard let kind = string("kind").flatMap(WireSubagentActivity.Kind.init(rawValue:)) else { return nil }
            body = .subAgentActivity(WireSubagentActivity(
                kind: kind, threadID: string("agent_thread_id") ?? "", path: string("agent_path") ?? "",
                model: string("model"), effort: string("reasoning_effort")
            ))
        case "CollabAgentToolCall":
            let states = (item["agents_states"]?.objectValue ?? [:]).compactMapValues { state in
                state["status"]?.stringValue.map { WireCollabAgentState(status: $0, message: state["message"]?.stringValue) }
            }
            body = .collabAgentToolCall(WireItem.Collab(
                tool: string("tool") ?? "", status: string("status") ?? "completed", prompt: string("prompt"),
                model: string("model"), receiverThreadIDs: item["receiver_thread_ids"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                agentsStates: states
            ))
        case "Extension" where string("kind") == "web.search":
            body = .webSearch(query: string("query") ?? "", action: item["action"])
        default:
            return nil
        }
        // Rollout records hold finished items only.
        return WireItem(id: id, body: body, completedAtMs: 0)
    }

    static func content(_ item: JSONValue) -> ConversationItem.Content {
        let type = item["type"]?.stringValue ?? "unknown"
        let texts = item["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
        switch type {
        case "UserMessage":
            if texts.count == 1, let replies = AsyncQuestions.replies(in: texts[0]) {
                return .userPrompt(UserPrompt(parts: [], clientID: item["client_id"]?.stringValue, questionReplies: replies))
            }
            return .userPrompt(UserPrompt(
                parts: texts.map { .typed($0) }, clientID: item["client_id"]?.stringValue
            ))
        case "AgentMessage":
            return .assistantText(texts.joined())
        case "Reasoning":
            let summary = item["summary_text"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let raw = item["raw_content"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return .reasoning(Reasoning(summary: summary.joined(separator: "\n\n"), text: raw.joined(separator: "\n\n")))
        default:
            let id = item["id"]?.stringValue ?? type
            if let wire = wireItem(item, id: id) {
                return ItemMapper.content(wire)
            }
            return .tool(ToolUse(id: id, name: type, kind: .other, input: item, status: .completed))
        }
    }

    /// A running daemon can resume a thread without replaying usage. Ignore the unfinished line at the end.
    static func latestContext(in data: Data, model: String?) -> (tokens: Int, window: Int?)? {
        let newline = UInt8(ascii: "\n")
        let usage = Data(#""token_count""#.utf8)
        let context = Data(#""turn_context""#.utf8)
        var expectedModel = model
        var tokens: Int?
        var window: Int?
        var end = data.lastIndex(of: newline)
        while let stop = end {
            end = data[..<stop].lastIndex(of: newline)
            let line = data[(end.map { $0 + 1 } ?? data.startIndex)..<stop]
            guard line.range(of: usage) != nil || line.range(of: context) != nil,
                  let record = try? JSONValue.parse(Data(line)), let payload = record["payload"] else { continue }
            if record["type"] == "turn_context", let saved = payload["model"]?.stringValue {
                if let expectedModel, saved != expectedModel { return tokens.map { ($0, nil) } }
                if window != nil { break }
                expectedModel = saved
                continue
            }
            guard record["type"] == "event_msg", payload["type"] == "token_count",
                  let info = payload["info"] else { continue }
            let usage = contextUsage(info)
            guard let count = usage.tokens, count >= 0 else { continue }
            if tokens == nil { tokens = count }
            if window == nil, let limit = usage.window, limit > 0 { window = limit }
        }
        return tokens.map { ($0, window) }
    }

    private static func contextUsage(_ info: JSONValue) -> (tokens: Int?, window: Int?) {
        (info["last_token_usage"]?["total_tokens"]?.intValue, info["model_context_window"]?.intValue)
    }

    private mutating func applyTokens(_ info: JSONValue) {
        let usage = Self.contextUsage(info)
        let total = info["total_token_usage"]
        SettingsMapper.updateContext(tokens: usage.tokens, window: usage.window, in: &status)
        status.inputTokens = total?["input_tokens"]?.intValue
        status.cachedInputTokens = total?["cached_input_tokens"]?.intValue
        status.outputTokens = total?["output_tokens"]?.intValue
        status.reasoningOutputTokens = total?["reasoning_output_tokens"]?.intValue
    }

    private static func date(_ text: String) -> Date? {
        try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
    }
}
