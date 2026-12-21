@testable import ClaudeKit
import AgentKit
import Foundation
import Testing

/// Prompt and reply lines chained through `parentUuid`; `padding` makes each line long enough for small tails.
private enum Chain {
    static let padding = String(repeating: "x", count: 80)

    static func prompt(_ id: String, parent: String?) -> String {
        let parent = parent.map { #""\#($0)""# } ?? "null"
        return #"{"parentUuid":\#(parent),"isSidechain":false,"type":"user","message":{"role":"user","content":"Prompt \#(id) \#(padding)"},"uuid":"p\#(id)","timestamp":"2026-11-17T16:03:37.218Z"}"#
    }

    static func reply(_ id: String) -> String {
        #"{"parentUuid":"p\#(id)","isSidechain":false,"type":"assistant","message":{"id":"m\#(id)","role":"assistant","model":"claude-haiku","content":[{"type":"text","text":"Reply \#(id) \#(padding)"}]},"uuid":"r\#(id)","timestamp":"2026-11-17T16:03:38.181Z"}"#
    }

    /// `turns` prompt and reply pairs, then one turn forking from the reply of turn 2 (a rewind), then a title.
    static func rewound(turns: Int) -> [String] {
        var lines: [String] = []
        for turn in 0..<turns {
            lines.append(prompt("\(turn)", parent: turn == 0 ? nil : "r\(turn - 1)"))
            lines.append(reply("\(turn)"))
        }
        lines.append(prompt("fork", parent: "r2"))
        lines.append(reply("fork"))
        lines.append(#"{"type":"custom-title","customTitle":"Title"}"#)
        return lines
    }

    static func file(_ lines: some Sequence<String>) -> Data { Data(lines.map { $0 + "\n" }.joined().utf8) }

    static func parsed(_ lines: [String]) -> [TranscriptLine] {
        TranscriptTail.parse(lines.map { Data($0.utf8) }, includeSidechains: false)
    }
}

@Suite struct TranscriptTailTests {
    private func readTail(_ data: Data, initialBytes: UInt64, blocks: Int) -> [TranscriptLine]? {
        TranscriptTail(initialBytes: initialBytes, blocks: blocks, includeSidechains: false).lines(size: UInt64(data.count)) {
            data.subdata(in: Int($0)..<(Int($0) + $1))
        }
    }

    @Test func cutKeepsLinesAfterFirstNewline() {
        let cut = TranscriptTail.cut(Data("ab\ncd\n\nef".utf8))
        #expect(cut.head == Data("ab".utf8))
        #expect(cut.lines == [Data("cd".utf8), Data("ef".utf8)])
        #expect(TranscriptTail.cut(Data("abc".utf8)).head == Data("abc".utf8))
    }

    @Test func tailIsSuffixOfWholeLinesWithEnoughBlocks() throws {
        let lines = Chain.rewound(turns: 40)
        // A line still being written ends the file.
        let data = Chain.file(lines) + Data(#"{"parentUuid":"rfork","type":"user""#.utf8)
        let full = Chain.parsed(lines)
        let tail = try #require(readTail(data, initialBytes: 300, blocks: 6))
        #expect(tail.count < full.count)
        #expect(Array(full.suffix(tail.count)) == tail)
        #expect(ConversationTurns.blocks(ClaudeConversation.items(Transcript(lines: tail).entries), isWorking: false).count > 6)
    }

    @Test func tailStopsGrowingAtHalfTheFile() throws {
        let lines = Chain.rewound(turns: 40)
        let data = Chain.file(lines)
        let tail = try #require(readTail(data, initialBytes: 300, blocks: 1000))
        #expect(Chain.file(lines.suffix(tail.count)).count <= data.count / 2)
        #expect(Chain.file(lines.suffix(tail.count + 2)).count > data.count / 4)
        #expect(Array(Chain.parsed(lines).suffix(tail.count)) == tail)
    }

    @Test func noTailForShortFileOrUnfinishedLine() {
        let data = Chain.file(Chain.rewound(turns: 2))
        #expect(readTail(data, initialBytes: UInt64(data.count / 2 + 1), blocks: 1) == nil)
        let unfinished = data + Data(String(repeating: "y", count: 400).utf8)
        #expect(readTail(unfinished, initialBytes: 300, blocks: 1) == nil)
    }

    /// The tail misses the fork point of the rewind, so its branch is wrong; the complete snapshot replaces it.
    @Test func completeSnapshotReplacesTailBranch() throws {
        let lines = Chain.rewound(turns: 40)
        let full = Chain.parsed(lines)
        let tail = try #require(readTail(Chain.file(lines), initialBytes: 300, blocks: 2))
        var transcript = Transcript()
        transcript.apply(.snapshot(tail, complete: false))
        #expect(transcript.entries.contains { $0.id.hasPrefix("r39") })
        transcript.apply(.snapshot(full, complete: true))
        #expect(transcript == Transcript(lines: full))
        #expect(!transcript.entries.contains { $0.id.hasPrefix("r39") })
        #expect(transcript.title == "Title")

        let next = Chain.parsed([Chain.prompt("next", parent: "rfork")])
        transcript.apply(.appended(next))
        #expect(transcript == Transcript(lines: full + next))
    }

    @Test func sourceYieldsTailThenFullThenAppends() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let file = projects.appending(path: "p/s.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = Chain.rewound(turns: 40)
        try Chain.file(lines).write(to: file)
        let source = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20), tailBytes: 300, tailBlocks: 4)
        var iterator = source.lines(TranscriptID(session: "s")).makeAsyncIterator()

        let first = try #require(try await iterator.next())
        guard case let .snapshot(tail, complete: false) = first else { Issue.record("expected tail, got \(first)"); return }
        let full = Chain.parsed(lines)
        #expect(!tail.isEmpty && tail.count < full.count)
        #expect(Array(full.suffix(tail.count)) == tail)
        #expect(try await iterator.next() == .snapshot(full, complete: true))

        let appended = Chain.prompt("next", parent: "rfork")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((appended + "\n").utf8))
        try handle.close()
        #expect(try await iterator.next() == .appended(Chain.parsed([appended])))
    }
}
