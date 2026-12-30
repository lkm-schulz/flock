@testable import ClaudeKit
import Foundation
import Testing

@Suite struct TranscriptContextTests {
    private let date = Date(timeIntervalSince1970: 1_798_000_000)

    private func assistant(_ usage: String, model: String = "claude-opus-5-6", sidechain: Bool = false, after seconds: Double = 0) -> String {
        let stamp = date.addingTimeInterval(seconds).formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        return #"{"parentUuid":"p","isSidechain":\#(sidechain),"type":"assistant","timestamp":"\#(stamp)Z","message":{"model":"\#(model)","usage":{\#(usage)}}}"#
    }

    private func latest(_ lines: [String]) -> TranscriptContext? {
        TranscriptContext.latest(in: Data(lines.map { $0 + "\n" }.joined().utf8))
    }

    private let hour = #""input_tokens":1,"cache_read_input_tokens":10,"cache_creation_input_tokens":5,"output_tokens":4,"cache_creation":{"ephemeral_1h_input_tokens":5}"#
    private let read = #""input_tokens":2,"cache_read_input_tokens":30,"cache_creation_input_tokens":0,"output_tokens":8,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0}"#

    @Test func readsLastRequestOfMainConversation() throws {
        let context = try #require(latest([
            assistant(hour), assistant(read, after: 60), assistant(hour, sidechain: true, after: 70),
            assistant(#""input_tokens":0,"output_tokens":0"#, model: "<synthetic>", after: 80),
            assistant(#""input_tokens":0,"output_tokens":0"#, after: 90),
        ]))
        #expect(context.tokens == 40)
        #expect(context.model == "claude-opus-5-6")
        #expect(context.date == date.addingTimeInterval(60))
        // The earlier request that wrote the cache states the lifetime.
        #expect(context.cacheExpiry == date.addingTimeInterval(3660))
    }

    @Test func ignoresCutLines() {
        let line = assistant(hour)
        #expect(TranscriptContext.latest(in: Data((line.dropFirst(20) + "\n" + line).utf8)) == nil)
    }

    @Test func cacheLifetimeStaysUnknownWithoutRecord() throws {
        #expect(try #require(latest([assistant(read)])).cacheExpiry == nil)
        #expect(try #require(latest([assistant(#""input_tokens":9,"output_tokens":1"#)])).cacheExpiry == nil)
        let short = #""cache_read_input_tokens":3,"cache_creation":{"ephemeral_5m_input_tokens":7}"#
        #expect(try #require(latest([assistant(short)])).cacheExpiry == date.addingTimeInterval(300))
    }

    @Test func readsDateWithoutFraction() throws {
        let line = #"{"type":"assistant","timestamp":"2026-12-22T10:00:00Z","message":{"model":"m","usage":{"input_tokens":1}}}"#
        #expect(try #require(latest([line])).date == TranscriptParser.parseDate("2026-12-22T10:00:00Z"))
    }

    @Test func compactionInvalidatesTokensAndCache() throws {
        let boundary = #"{"type":"system","subtype":"compact_boundary","compactMetadata":{"postTokens":17000}}"#
        let compacted = try #require(latest([assistant(hour), boundary]))
        #expect(compacted.tokens == nil)
        #expect(compacted.cacheExpiry == nil)
        #expect(compacted.model == "claude-opus-5-6")
        let continued = try #require(latest([assistant(hour), boundary, assistant(read, after: 60)]))
        #expect(continued.tokens == 40)
        #expect(continued.cacheExpiry == nil)
    }
}
