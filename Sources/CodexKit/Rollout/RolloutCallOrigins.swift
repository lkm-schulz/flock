import Foundation
import HerdrKit

/// Turn and start time of tool calls, read from a Codex rollout file. Pure.
///
/// `thread/turns/list` omits a command item while its process runs after its turn ended (`docs/research/codex.md` Q12,
/// Background Terminals); the rollout records the model call that started it.
///
/// Contract:
/// - `origins(of:in:)` scans the rollout for `response_item` `function_call` and `custom_tool_call` records whose
///   `call_id` is in `callIDs` (the call id is the id of the command item).
/// - The turn is the `turn_id` of the record metadata, else the turn of the latest `turn_context` before it.
/// - Calls without a record are absent from the result; the first record of a call wins.
enum RolloutCallOrigins {
    struct Origin: Sendable, Hashable {
        var turnID: String
        var started: Date?
    }

    static func origins(of callIDs: Set<String>, in data: Data) -> [String: Origin] {
        guard !callIDs.isEmpty else { return [:] }
        var origins: [String: Origin] = [:]
        var turn: String?
        let turnContext = Data(#""type":"turn_context""#.utf8)
        let callMarker = Data(#""call_id""#.utf8)
        var start = data.startIndex
        while start < data.endIndex, origins.count < callIDs.count {
            let end = data[start...].firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
            let line = data[start..<end]
            start = end < data.endIndex ? data.index(after: end) : end
            // Only the two kinds of record matter; parsing every line of a large rollout would cost far more.
            let isContext = line.range(of: turnContext) != nil
            guard isContext || line.range(of: callMarker) != nil, let value = try? JSONValue.parse(Data(line)) else { continue }
            let payload = value["payload"]
            if value["type"]?.stringValue == "turn_context" {
                turn = payload?["turn_id"]?.stringValue ?? turn
                continue
            }
            guard value["type"]?.stringValue == "response_item",
                  ["function_call", "custom_tool_call"].contains(payload?["type"]?.stringValue ?? ""),
                  let call = payload?["call_id"]?.stringValue, callIDs.contains(call), origins[call] == nil,
                  let turnID = payload?["internal_chat_message_metadata_passthrough"]?["turn_id"]?.stringValue ?? turn
            else { continue }
            let started = value["timestamp"]?.stringValue.flatMap {
                try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
            }
            origins[call] = Origin(turnID: turnID, started: started)
        }
        return origins
    }
}
