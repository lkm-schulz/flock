import FileStoreKit
import Foundation
import HerdrKit

/// Context of the last request in a Claude Code transcript.
///
/// Contract of `latest(in:)` (pure):
/// - Reads `data`, the end of a transcript, backwards and stops at the last assistant record of the main conversation
///   that has a model and token counts. A line cut by the start of `data` is ignored.
/// - `tokens` is nil after a compaction without a later request: the transcript states the size of the summary, which
///   leaves out system prompt and tools.
/// - `cacheExpiry` is nil when the records of `data` don't state a cache lifetime.
package struct TranscriptContext: Sendable, Equatable {
    package var tokens: Int?
    /// Model ID without context suffix; Claude Code doesn't record the size of the context window.
    package var model: String
    package var date: Date?
    /// End of the prompt cache written or read by the request.
    package var cacheExpiry: Date?

    package static func latest(in data: Data) -> TranscriptContext? {
        let usageKey = Data(#""usage""#.utf8)
        let boundaryKey = Data(#""compact_boundary""#.utf8)
        var latest: TranscriptContext?
        var compacted = false
        for line in LinesFromEnd(data) {
            guard line.range(of: usageKey) != nil || line.range(of: boundaryKey) != nil,
                  let entry = try? JSONValue.parse(Data(line)), entry["isSidechain"]?.boolValue != true else { continue }
            if entry["subtype"]?.stringValue == "compact_boundary" {
                // Records before the compaction can't state the lifetime of the later cache.
                if latest != nil { return latest }
                compacted = true
                continue
            }
            let message = entry["message"], usage = message?["usage"]
            guard entry["type"]?.stringValue == "assistant", let model = message?["model"]?.stringValue,
                  model != "<synthetic>", let tokens = TranscriptParser.contextTokens(usage), tokens > 0 else { continue }
            if latest == nil {
                let date = entry["timestamp"]?.stringValue.flatMap(TranscriptParser.parseDate)
                latest = TranscriptContext(tokens: compacted ? nil : tokens, model: model, date: date)
                let cached = ["cache_read_input_tokens", "cache_creation_input_tokens"].contains { (usage?[$0]?.intValue ?? 0) > 0 }
                guard !compacted, date != nil, cached else { return latest }
            }
            // A request that only reads the cache doesn't state the lifetime; the request that wrote the cache does.
            if let lifetime = lifetime(usage?["cache_creation"]) {
                let expiry = latest?.date?.addingTimeInterval(lifetime)
                latest?.cacheExpiry = expiry
                return latest
            }
        }
        return latest
    }

    /// Longest lifetime among the cache entries a request wrote.
    private static func lifetime(_ creation: JSONValue?) -> TimeInterval? {
        if (creation?["ephemeral_1h_input_tokens"]?.intValue ?? 0) > 0 { return 3600 }
        return (creation?["ephemeral_5m_input_tokens"]?.intValue ?? 0) > 0 ? 300 : nil
    }
}
