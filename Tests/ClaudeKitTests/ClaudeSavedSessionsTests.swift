import AgentKit
@testable import ClaudeKit
import Foundation
import Testing

@Suite struct ClaudeSavedSessionsTests {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let prompt = #"{"type":"user","uuid":"p","timestamp":"2026-12-22T10:00:05Z","message":{"role":"user","content":"Fix it"}}"#
    private let reply = #"{"type":"assistant","uuid":"r","parentUuid":"p","timestamp":"2026-12-22T10:00:09.500Z","message":{"id":"m","model":"claude-opus-5-6","content":[{"type":"text","text":"Fixed"}],"usage":{"input_tokens":70,"output_tokens":7}}}"#

    private func source(_ lines: [String]) throws -> ClaudeSavedSessions {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "a.jsonl")
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file)
        return ClaudeSavedSessions { $0 == "a" ? file : nil }
    }

    private func date(_ text: String) -> Date? { TranscriptParser.parseDate(text) }

    @Test func readsStartLastActivityAndExchange() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try source([
            #"{"type":"mode","mode":"normal"}"#, #"{"type":"attachment","timestamp":"2026-12-22T10:00:00Z"}"#, prompt, reply,
            #"{"type":"system","subtype":"away_summary","timestamp":"2026-12-22T11:00:00Z"}"#,
        ])
        let sessions = source.read(["a", "gone"])
        let saved = try #require(try sessions["a"]?.get())
        #expect(saved.started == date("2026-12-22T10:00:00Z"))
        #expect(saved.updated == date("2026-12-22T10:00:09.500Z"))
        #expect(saved.model == "Opus 5.6")
        #expect(saved.context?.tokens == 77)
        #expect(saved.context?.date == saved.updated)
        #expect(throws: SavedSessionError.missing) { try sessions["gone"]?.get() }
        #expect(try source.lastExchange("a") == SavedExchange(request: "Fix it", reply: "Fixed"))
        #expect(throws: SavedSessionError.missing) { try source.lastExchange("gone") }
    }

    @Test func compactionWithoutEarlierRequestLeavesContextUnknown() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try source([#"{"type":"system","subtype":"compact_boundary"}"#]).read(["a"])["a"]?.get()
        #expect(saved?.context == .init())
    }

    @Test func tellsNoMessageFromMessageOutsideTheTail() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try source([#"{"type":"mode","mode":"normal"}"#]).lastExchange("a") == nil)
        let filler = #"{"type":"progress","data":""# + String(repeating: "x", count: SavedSessionLimits.tail) + #""}"#
        #expect(throws: SavedSessionError.messageNotFound) { try source([prompt, reply, filler, #"{"type":"mode"}"#]).lastExchange("a") }
    }
}
