import AgentKit
import HerdrKit

/// Claude repeats message IDs and token counts on each block of a model response.
struct ClaudeUsage: Hashable, Sendable {
    let messageID: String
    let tokens: TurnUsage

    init?(_ message: JSONValue?) {
        guard let id = message?["id"]?.stringValue, !id.isEmpty,
              message?["model"] != "<synthetic>" else { return nil }
        messageID = id
        let usage = message?["usage"]
        let read = usage?["cache_read_input_tokens"]?.intValue
        let written = usage?["cache_creation_input_tokens"]?.intValue
        let input = usage?["input_tokens"]?.intValue.map { $0 + (read ?? 0) + (written ?? 0) }
        tokens = TurnUsage(
            input: input, cachedInput: read, cacheWrite: written, output: usage?["output_tokens"]?.intValue,
            reasoning: usage?["output_tokens_details"]?["thinking_tokens"]?.intValue
        )
    }

    static func total(in entries: ArraySlice<TranscriptEntry>) -> TurnUsage? {
        var requests: [String: TurnUsage] = [:]
        for entry in entries.reversed() {
            guard entry.belongsToResponse else { break }
            if let usage = entry.usage, requests[usage.messageID] == nil {
                requests[usage.messageID] = usage.tokens
            }
        }
        guard !requests.isEmpty else { return nil }
        func sum(_ field: KeyPath<TurnUsage, Int?>) -> Int? {
            var total = 0
            for request in requests.values {
                guard let count = request[keyPath: field] else { return nil }
                total += count
            }
            return total
        }
        var usage = TurnUsage(
            input: sum(\.input), cachedInput: sum(\.cachedInput), cacheWrite: sum(\.cacheWrite),
            output: sum(\.output), reasoning: sum(\.reasoning)
        )
        guard usage != TurnUsage() else { return nil }
        usage.requests = requests.count
        return usage
    }
}

extension TranscriptEntry {
    var belongsToResponse: Bool {
        switch content {
        case .assistantText, .thinking, .toolCall, .compactBoundary: true
        case .notice(let notice): notice.kind == .info || notice.kind == .warning
        default: false
        }
    }
}
