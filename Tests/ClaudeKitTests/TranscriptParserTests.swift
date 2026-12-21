@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing

/// Record shapes of Claude Code 2.1.326 transcripts, trimmed and anonymised.
private enum RealShape {
    static let lines: [String] = [
        #"{"type":"permission-mode","permissionMode":"default","sessionId":"s1"}"#,
        #"{"parentUuid":null,"isSidechain":false,"promptId":"p1","type":"user","message":{"role":"user","content":[{"type":"text","text":"[Image #1] what is this?"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]},"uuid":"u1","timestamp":"2026-11-17T10:00:00.000Z","permissionMode":"default"}"#,
        #"{"parentUuid":"u1","isSidechain":false,"type":"user","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"[Image: source: /tmp/shot.png]"}]},"uuid":"u2"}"#,
        #"{"parentUuid":"u2","isSidechain":false,"type":"assistant","message":{"model":"claude-haiku-5-5","role":"assistant","content":[{"type":"thinking","thinking":"","signature":"sig"},{"type":"tool_use","id":"toolu_1","name":"Agent","input":{"subagent_type":"Explore","description":"Find files","prompt":"Look around"}},{"type":"future_block"}]},"uuid":"a1","thinkingDurationMs":800,"effort":"medium"}"#,
        #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":[{"type":"text","text":"Found 3 files"}]}]},"uuid":"u3","toolUseResult":{"agentId":"ag1","status":"completed"}}"#,
        #"{"parentUuid":"u3","isSidechain":false,"type":"attachment","attachment":{"type":"queued_command","prompt":"also check tests","commandMode":"prompt"},"uuid":"q1"}"#,
        #"{"parentUuid":"q1","isSidechain":false,"type":"attachment","attachment":{"type":"queued_command","prompt":"peer note","commandMode":"prompt","origin":{"kind":"peer"}},"uuid":"q2"}"#,
        #"{"parentUuid":"q1","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"uuid":"u4"}"#,
        #"{"parentUuid":"u4","isSidechain":false,"type":"assistant","message":{"model":"<synthetic>","role":"assistant","content":[{"type":"text","text":"API Error: 529 Overloaded"}]},"uuid":"a2","isApiErrorMessage":true,"error":"unknown"}"#,
        #"{"parentUuid":null,"isSidechain":false,"type":"system","subtype":"compact_boundary","content":"Conversation compacted","level":"info","compactMetadata":{"trigger":"manual","preTokens":1000},"uuid":"c1"}"#,
        #"{"parentUuid":"c1","isSidechain":false,"type":"attachment","attachment":{"type":"plan_mode"},"uuid":"x1"}"#,
        #"{"parentUuid":"x1","isSidechain":false,"type":"user","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"Summary of the session"},"uuid":"cs1"}"#,
        #"{"parentUuid":"cs1","isSidechain":false,"type":"system","subtype":"informational","content":"Hook failed","level":"warning","uuid":"i1"}"#,
        #"{"type":"ai-title","aiTitle":"Inspect screenshot","sessionId":"s1"}"#,
        #"{"type":"custom-title","customTitle":"Screenshot review","sessionId":"s1"}"#,
        #"{"type":"api-request-blob","data":"truncated, not JSON"#,
        #"{"parentUuid":"i1","isSidechain":false,"type":"future-record","uuid":"f1"}"#,
    ]

    static var records: [TranscriptRecord] { lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) } }
}

@Suite struct TranscriptParserTests {
    @Test func appendingOneEntryProjectsOnlyTheNewItem() {
        var transcript = Transcript()
        for index in 0..<1_000 {
            let entry = TranscriptEntry(id: String(index), timestamp: nil, content: .assistantText("text"))
            let touched = transcript.applyTrackingEntries([.entry(entry)])
            #expect(touched == [index])
        }
    }

    @Test func incrementalEntriesMatchFullProjection() {
        for size in [1, 3, RealShape.records.count] {
            var transcript = Transcript()
            var projected = Conversation()
            let records = RealShape.records + RealShape.records
            for start in stride(from: 0, to: records.count, by: size) {
                let batch = Array(records[start...].prefix(size))
                let indices = transcript.applyTrackingEntries(batch)
                projected.apply(.upsert(indices.map { ClaudeConversation.item(transcript.entries[$0]) }))
                #expect(projected.items == ClaudeConversation.items(transcript.entries))
            }
        }
    }

    @Test func showsMessagesSentToARunningSubagent() {
        let sent = #"{"parentUuid":"a1","isSidechain":true,"agentId":"ag1","type":"user","message":{"role":"user","content":"The user sent a new message while you were working:\nSay PINGA in your next reply.\n\nThis is how Claude Code surfaces messages the user sends mid-turn \u2014 within the running turn. Address the message above as you continue this turn."},"isMeta":true,"uuid":"m1","origin":{"kind":"human"}}"#
        let peer = sent.replacingOccurrences(of: #""kind":"human""#, with: #""kind":"peer""#)
        // A subagent in the middle of a turn records the message as a queued command without `commandMode`.
        let queued = #"{"parentUuid":"a2","isSidechain":true,"agentId":"ag1","attachment":{"type":"queued_command","prompt":"Remember KIWI.","source_uuid":"s1","origin":{"kind":"human"},"isMeta":true},"type":"attachment","uuid":"m2"}"#
        let records = [sent, peer, queued].flatMap { TranscriptParser.records(line: Data($0.utf8), includeSidechains: true) }
        let entries = Transcript(records: records).entries
        #expect(entries.map(\.id) == ["m1", "m2"])
        #expect(entries.first?.content == .userPrompt(UserPrompt(text: "Say PINGA in your next reply.")))
        #expect(entries.last?.content == .userPrompt(UserPrompt(text: "Remember KIWI.")))
    }

    @Test func assemblesRealShapeTranscript() throws {
        let transcript = Transcript(records: RealShape.records)
        #expect(transcript.title == "Screenshot review")
        #expect(transcript.permissionMode == .default)
        #expect(transcript.model == "claude-haiku-5-5")
        #expect(transcript.effort == .medium)
        let entries = transcript.entries
        #expect(entries.map(\.id) == ["u1", "a1-0", "a1-1", "q1", "u4", "a2", "c1", "i1"])
        let png = try #require(Data(base64Encoded: "iVBORw0KGgo="))
        #expect(entries[0].content == .userPrompt(UserPrompt(
            text: "what is this?", imagePaths: ["/tmp/shot.png"], images: [InlineImage(mediaType: "image/png", data: png)]
        )))
        #expect(entries[1].content == .thinking(durationMilliseconds: 800))
        #expect(entries[1].model == "claude-haiku-5-5")
        guard case let .toolCall(call) = entries[2].content else { Issue.record("expected tool call"); return }
        #expect(call.subagent == SubagentInvocation(agentType: "Explore", description: "Find files", prompt: "Look around"))
        #expect(call.result == ToolResult(content: "Found 3 files", subagentID: "ag1"))
        #expect(entries[3].content == .userPrompt(UserPrompt(text: "also check tests")))
        #expect(entries[4].content == .notice(Notice(kind: .interrupted, text: "Request interrupted by user")))
        #expect(entries[5].content == .notice(Notice(kind: .apiError, text: "API Error: 529 Overloaded")))
        #expect(entries[5].model == nil)
        #expect(entries[6].content == .compactBoundary(summary: "Summary of the session"))
        #expect(entries[7].content == .notice(Notice(kind: .warning, text: "Hook failed")))
    }

    @Test func reapplyingRecordsChangesNothing() {
        var transcript = Transcript(records: RealShape.records)
        let once = transcript
        transcript.apply(RealShape.records)
        #expect(transcript == once)
    }

    @Test func summaryWithoutBoundaryIsAppended() {
        let summary = TranscriptEntry(id: "cs", content: .compactBoundary(summary: "earlier"))
        let transcript = Transcript(records: [.compactSummary(summary)])
        #expect(transcript.entries == [summary])
    }

    @Test func skipsNonConversationLinesBeforeDecoding() {
        #expect(TranscriptParser.leadingType(Data(#"{"type":"api-request-blob","x":1}"#.utf8)) == "api-request-blob")
        #expect(TranscriptParser.leadingType(Data(#"{"parentUuid":null,"type":"user"}"#.utf8)) == nil)
        #expect(TranscriptParser.records(line: Data(#"{"type":"queue-operation","operation":"enqueue"}"#.utf8)).isEmpty)
    }

    @Test func keepsPromptsStartingWithMarkup() {
        for text in ["<div class=\"x\"> why is this wrapped?", "<T> is unresolved", "<!-- note --> keep"] {
            #expect(TranscriptParser.userContent(text) == .userPrompt(UserPrompt(text: text)))
        }
        for text in [
            "<system-reminder>x</system-reminder>", "<task-notification>\n<task-id>1</task-id>", "<local-command-caveat>c",
            "<local-command-stdout>out</local-command-stdout>", "<bash-input>ls</bash-input>", "<new-diagnostics>d",
        ] {
            #expect(TranscriptParser.userContent(text) == nil)
        }
    }

    @Test func sourceResumesWhenTranscriptReappears() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let file = projects.appending(path: "p/s.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"type":"custom-title","customTitle":"T\#(0)"}"#
        try Data((line + "\n").utf8).write(to: file)
        let source = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20))
        var iterator = source.lines(TranscriptID(session: "s")).makeAsyncIterator()
        #expect(try await iterator.next() == .snapshot([TranscriptLine(records: [.customTitle("T0")])], complete: true))
        try FileManager.default.removeItem(at: file)
        try await Task.sleep(for: .milliseconds(100))
        let lines = [line, #"{"type":"custom-title","customTitle":"T1"}"#]
        // Atomic: a plain write creates the file empty first, and a poll in that window sees a truncated file, which
        // the contract re-reads from its start.
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
        #expect(try await iterator.next() == .appended([TranscriptLine(records: [.customTitle("T1")])]))
    }

    @Test func sourceYieldsEmptyFirstElementForMissingTranscript() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let file = projects.appending(path: "p/s.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20))
        var iterator = source.lines(TranscriptID(session: "s")).makeAsyncIterator()
        #expect(try await iterator.next() == .snapshot([], complete: true))
        try Data(#"{"type":"custom-title","customTitle":"T0"}"#.appending("\n").utf8).write(to: file)
        #expect(try await iterator.next() == .appended([TranscriptLine(records: [.customTitle("T0")])]))
    }
}

@Suite struct PromptTextTests {
    @Test func splitsTypedAndPastedParts() {
        let text = "intro\n\n<pasted_content id=\"6d3a\">\n - indented\n   more\n</pasted_content id=\"6d3a\">\n\n\nwhat does this mean?"
        #expect(PromptText.parts(text) == [.typed("intro"), .pasted(" - indented\n   more"), .typed("what does this mean?")])
        #expect(PromptText.parts("<pasted_content>\nold form\n</pasted_content>") == [.pasted("old form")])
    }

    @Test func unclosedTagStaysTypedText() {
        #expect(PromptText.parts("<pasted_content id=\"1\">\nno end") == [.typed("<pasted_content id=\"1\">\nno end")])
        #expect(PromptText.parts("  ") == [])
    }

    @Test func normalizedDropsMarkupAndWhitespace() {
        let recorded = "[Image #13]\n\n<pasted_content id=\"7d19\">\nfirst  line\n\nsecond\n</pasted_content id=\"7d19\">\n"
        #expect(PromptText.normalized(recorded) == "first line second")
        #expect(PromptText.normalized("[Image: source: /tmp/a b.png] look") == "look")
    }

    @Test func pastedPromptParsesWithoutTagsAndQueuedImagesStay() throws {
        let lines = [
            #"{"type":"user","message":{"role":"user","content":"<pasted_content id=\"7d19\">\nline one\nline two\n</pasted_content id=\"7d19\">"},"uuid":"u1"}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","prompt":[{"type":"text","text":"[Image #15] And now?"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}],"commandMode":"prompt","origin":{"kind":"human"}},"uuid":"q1"}"#,
        ]
        let entries = Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) }).entries
        guard case let .userPrompt(pasted) = entries.first?.content else { Issue.record("expected prompt"); return }
        #expect(pasted.parts == [.pasted("line one\nline two")])
        #expect(pasted.text == "line one\nline two")
        let png = try #require(Data(base64Encoded: "iVBORw0KGgo="))
        #expect(entries.last?.content == .userPrompt(UserPrompt(text: "And now?", images: [InlineImage(mediaType: "image/png", data: png)])))
    }
}

/// `/context` output of Claude Code 2.1.327 as recorded, shortened: SGR styles inside `local-command-stdout`.
private let contextRecord = #"{"parentUuid":"p1","isSidechain":false,"type":"system","subtype":"local_command","content":"<local-command-stdout> \u001b[1mContext usage\u001b[22m\n\u001b[38;2;136;136;136m⛁ \u001b[38;2;153;153;153m⛁ ⛶ \u001b[39m  Haiku 5.5\n                      \u001b[38;2;255;193;7m⛁\u001b[39m Skills: \u001b[38;2;153;153;153m3.3k tokens (1%)\u001b[39m</local-command-stdout>","level":"info","uuid":"lc1","isMeta":false,"commandRun":{"command":"context","args":""}}"#

@Suite struct CommandOutputStyleTests {
    @Test func commandOutputHasNoEscapeSequences() throws {
        let entry = try #require(Transcript(records: TranscriptParser.records(line: Data(contextRecord.utf8))).entries.first)
        guard case let .commandOutput(output) = entry.content else { Issue.record("not command output"); return }
        #expect(!output.plain.contains("\u{1B}"))
        let gray = StyledText.Style(foreground: .rgb(red: 153, green: 153, blue: 153))
        #expect(Array(output.spans.prefix(4)) == [
            .init("Context usage", style: .init(bold: true)), .init("\n"),
            .init("⛁ ", style: .init(foreground: .rgb(red: 136, green: 136, blue: 136))), .init("⛁ ⛶ ", style: gray),
        ])
        #expect(output.plain.hasSuffix("⛁ Skills: 3.3k tokens (1%)"))
    }
}
