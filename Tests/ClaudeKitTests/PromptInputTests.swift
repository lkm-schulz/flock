@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing
import TestSupport

/// Bottom of Claude Code 2.1.326 pane screens as `pane.read` returns them with ANSI styles, rules shortened.
private enum Screen {
    static let rule = "\u{1B}[0m\u{1B}[38;2;136;136;136m────────────────────\u{1B}[0m"
    static let footer = """
          \u{1B}[0m\u{1B}[38;5;246mHaiku\u{A0}5.5\u{A0}(medium)\u{A0}|\u{A0}46.2k\u{1B}[0m\r
          \u{1B}[0m\u{1B}[38;2;255;193;7m⏵⏵ auto mode on\u{1B}[0m\u{1B}[38;2;153;153;153m (shift+tab to cycle)\u{1B}[0m
        """

    static func box(_ rows: String...) -> String {
        (["previous output\r", rule + "\r"] + rows.map { $0 + "\r" } + [rule + "\r", footer]).joined(separator: "\n")
    }

    static let empty = box("❯\u{A0}")
    static let suggestion = box("❯\u{A0}\u{1B}[0m\u{1B}[2mTry \"create a util logging.py that…\"\u{1B}[0m")
    static let typed = box("❯\u{A0}typed text here")
    /// After Restore conversation: the rewound prompt, one newline, one soft wrap.
    static let restored = box(
        "❯\u{A0}Run two Bash commands in parallel. Then reply with",
        "  exactly DONE2.",
        "  Reply with exactly the word GAMMA3 and nothing else."
    )
    /// A renamed session titles the top rule.
    static let renamed = (["previous output\r", "\u{1B}[0m\u{1B}[38;2;136;136;136m──────────── tidy-session ─\u{1B}[0m\r",
        "❯\u{A0}typed\r", rule + "\r", footer]).joined(separator: "\n")
    static let pasted = box("❯\u{A0}explain [Pasted text #1 +12 lines] please")
    static let dialog = """
        \(rule)\r
         Rewind\r
         ❯ 1. Restore conversation\r
           2. Never mind\r
        """
}

private func prompt(_ id: String, _ text: String) -> TranscriptEntry {
    TranscriptEntry(id: id, content: .userPrompt(UserPrompt(text: text)))
}

@Suite struct PromptInputTests {
    @Test func parsesTheInputBox() {
        #expect(PromptInputBox.parse(screen: Screen.empty) == PromptInputBox(rows: []))
        #expect(PromptInputBox.parse(screen: Screen.suggestion) == PromptInputBox(rows: []))
        #expect(PromptInputBox.parse(screen: Screen.typed) == PromptInputBox(rows: ["typed text here"]))
        #expect(PromptInputBox.parse(screen: Screen.restored)?.rows == [
            "Run two Bash commands in parallel. Then reply with", "exactly DONE2.",
            "Reply with exactly the word GAMMA3 and nothing else.",
        ])
        #expect(PromptInputBox.parse(screen: Screen.renamed) == PromptInputBox(rows: ["typed"]))
        #expect(PromptInputBox.parse(screen: Screen.dialog) == nil)
        #expect(PromptInputBox.parse(screen: "─ Worked for 1s ──────────────\r\n❯\u{A0}/resume\r\n" + Screen.dialog) == nil)
        #expect(PromptInputBox.parse(screen: "") == nil)
    }

    @Test func takeoverRecoversTheExactPrompt() throws {
        let rewound = "Run two Bash commands in parallel. Then reply with exactly DONE2.\nReply with exactly the word GAMMA3 and nothing else."
        let entries = [prompt("p1", rewound), prompt("p2", "other"), prompt("p3", rewound)]
        let box = try #require(PromptInputBox.parse(screen: Screen.restored))
        #expect(try box.takeover(entries: entries) == PromptInputBox.Takeover(text: rewound, promptID: "p3"))
    }

    @Test func takeoverOfConversationItemsMatchesAsEntriesDo() throws {
        let rewound = "Run two Bash commands in parallel. Then reply with exactly DONE2.\nReply with exactly the word GAMMA3 and nothing else."
        let entries = [prompt("p1", rewound), prompt("p2", "other"), prompt("p3", rewound)]
        let box = try #require(PromptInputBox.parse(screen: Screen.restored))
        #expect(try box.takeover(items: ClaudeConversation.items(entries)) == box.takeover(entries: entries))
    }

    @Test func takeoverWithoutMatchKeepsTheRows() throws {
        let box = try #require(PromptInputBox.parse(screen: Screen.typed))
        #expect(try box.takeover(entries: [prompt("p1", "typed text")]) == PromptInputBox.Takeover(text: "typed text here"))
        #expect(try PromptInputBox(rows: []).takeover(entries: []) == nil)
    }

    @Test func pastedPlaceholdersNeedAMatchingPrompt() throws {
        let box = try #require(PromptInputBox.parse(screen: Screen.pasted))
        #expect(throws: PromptInputError.placeholders) { try box.takeover(entries: [prompt("p1", "explain please")]) }
        let recorded = "explain\n\n<pasted_content id=\"a1\">\nline one\nline two\n</pasted_content id=\"a1\">\n\nplease"
        #expect(try box.takeover(entries: [prompt("p1", recorded)])?.promptID == "p1")
    }

    @Test func clearInputPressesCtrlUUntilTheInputReadsEmpty() async throws {
        let input = FakeHerdrCommands()
        let reader = ScriptedInputReader(reads: [PromptInputBox(rows: ["left"]), PromptInputBox(rows: [])])
        var controller = PaneAgentController(input: input, inputReader: reader)
        controller.pollInterval = .milliseconds(1)
        try await controller.clearInput(PromptInputBox(rows: ["a", "b"]), of: AgentTarget(pane: "w1:p1"))
        #expect(input.calls == [.sendKeys(Array(repeating: "ctrl+u", count: 4), "w1:p1")])

        let stuck = ScriptedInputReader(reads: Array(repeating: PromptInputBox(rows: ["x"]), count: 20))
        var failing = PaneAgentController(input: input, inputReader: stuck)
        failing.pollInterval = .milliseconds(1)
        await #expect(throws: ClaudeError.inputNotCleared) {
            try await failing.clearInput(PromptInputBox(rows: ["x"]), of: AgentTarget(pane: "w1:p1"))
        }
    }

    /// Herdr 0.9.5 returns SGR styles only for `format: "ansi"` and ignores `strip_ansi: false`; without styles the dim
    /// suggestion of a fresh session reads as typed text.
    @Test func readerKeepsTheDimSuggestionApart() async throws {
        let transport = FakeHerdrTransport()
        transport.setHandler { request in
            let styled = request.params["format"]?.stringValue == "ansi"
            let text = styled ? Screen.suggestion : Screen.suggestion.replacing(#/\u{1B}\[[0-9;]*m/#, with: "")
            return ["read": ["text": .string(text)]]
        }
        let box = try await PanePromptInputReader(transport: transport).input(of: PaneID(rawValue: "w1:p1"))
        #expect(box == PromptInputBox(rows: []))
    }

    @Test func rewindHidesEntriesUntilTheNextNode() {
        var transcript = Transcript(lines: [
            TranscriptLine(node: TranscriptNode(uuid: "u1", parent: nil), records: [.entry(prompt("u1", "first"))]),
            TranscriptLine(node: TranscriptNode(uuid: "u2", parent: "u1"), records: [.entry(prompt("u2", "second"))]),
        ])
        transcript.rewind(before: "u2")
        #expect(transcript.entries.map(\.id) == ["u1"])
        transcript.apply([TranscriptLine(records: [.title("Title")])])
        #expect(transcript.entries.map(\.id) == ["u1"])
        transcript.apply([TranscriptLine(node: TranscriptNode(uuid: "u3", parent: "u1"), records: [.entry(prompt("u3", "third"))])])
        #expect(transcript.entries.map(\.id) == ["u1", "u3"])
        #expect(transcript.title == "Title")
    }
}

/// `PromptInputReader` returning `reads` in order, then the last one.
private final class ScriptedInputReader: PromptInputReader, @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [PromptInputBox]

    init(reads: [PromptInputBox]) {
        self.reads = reads
    }

    func input(of pane: PaneID) async throws -> PromptInputBox? {
        lock.withLock { reads.count > 1 ? reads.removeFirst() : reads.first }
    }
}
