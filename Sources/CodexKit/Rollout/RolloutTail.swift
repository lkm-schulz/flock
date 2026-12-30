import AgentKit
import FileStoreKit
import Foundation
import HerdrKit

/// Facts about the end of a Codex rollout JSONL file (`$CODEX_HOME/sessions/**/rollout-*-<thread>.jsonl`), read
/// backwards, that the app-server does not report. Pure.
enum RolloutTail {
    // One record per model request; its totals already include all earlier requests in its turn, so the newest record wins.
    static func turnUsage(in data: Data, thread: String) -> [String: TurnUsage] {
        struct Record: Decodable {
            struct Payload: Decodable {
                let threadId: String
                let turnId: String
                let turnTokenUsage: WireTokenUsage.Breakdown
            }
            let type: String
            let payload: Payload
        }
        let marker = Data(#""token_usage_record""#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var totals: [String: TurnUsage] = [:]
        for line in LinesFromEnd(data) {
            if Task.isCancelled { break }
            guard line.range(of: marker) != nil, let record = try? decoder.decode(Record.self, from: line),
                  record.type == "token_usage_record", record.payload.threadId == thread else { continue }
            let turn = record.payload.turnId
            if let requests = totals[turn]?.requests {
                totals[turn]?.requests = requests + 1
            } else {
                totals[turn] = record.payload.turnTokenUsage.turnUsage(requests: 1)
            }
        }
        return totals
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

    /// A running daemon can resume a thread without replaying usage. Ignore the unfinished line at the end.
    /// Nil after a compaction without a later count: the counts before the compaction no longer apply.
    static func latestContext(in data: Data, model: String?) -> (tokens: Int, window: Int?)? {
        let usage = Data(#""token_count""#.utf8)
        let context = Data(#""turn_context""#.utf8)
        let compaction = Data(#""compacted""#.utf8)
        var expectedModel = model
        var tokens: Int?
        var window: Int?
        for line in LinesFromEnd(data) {
            guard line.range(of: usage) != nil || line.range(of: context) != nil || (tokens == nil && line.range(of: compaction) != nil),
                  let record = try? JSONValue.parse(Data(line)), let payload = record["payload"] else { continue }
            if record["type"] == "compacted", tokens == nil { return nil }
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

    /// Text of the last prompt and of the last reply after the prompt.
    static func lastExchange(in data: Data) -> (request: String?, reply: String?) {
        let marker = Data(#""item_completed""#.utf8)
        var reply: String?
        for line in LinesFromEnd(data) {
            guard line.range(of: marker) != nil, let item = (try? JSONValue.parse(Data(line)))?["payload"]?["item"],
                  let type = item["type"]?.stringValue, type == "UserMessage" || (type == "AgentMessage" && reply == nil)
            else { continue }
            let text = (item["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            guard !text.isEmpty else { continue }
            if type == "UserMessage" { return (text, reply) }
            reply = text
        }
        return (nil, reply)
    }

    private static func contextUsage(_ info: JSONValue) -> (tokens: Int?, window: Int?) {
        (info["last_token_usage"]?["total_tokens"]?.intValue, info["model_context_window"]?.intValue)
    }
}
