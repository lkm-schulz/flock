@testable import AntigravityKit
import AgentKit
import Foundation
import HerdrKit
import Testing

func fixtureURL(_ name: String, _ ext: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
}

func fixtureLines(_ name: String) throws -> [Data] {
    try Data(contentsOf: fixtureURL(name, "jsonl")).split(separator: UInt8(ascii: "\n")).map { Data($0) }
}

func fixtureJSON(_ name: String) throws -> JSONValue {
    try JSONValue.parse(Data(contentsOf: fixtureURL(name, "json")))
}

@Suite struct TranscriptParserTests {
    private func tool(_ items: [ConversationItem], _ id: String) throws -> ToolUse {
        let item = try #require(items.first { $0.id == id })
        guard case let .tool(tool) = item.content else { throw ParserTestError.notATool(id) }
        return tool
    }

    @Test func malformedLineShowsWarning() throws {
        var parser = TranscriptParser()
        let lines = try fixtureLines("transcript_full")
        let changed = parser.consume([lines[0], Data("{ not json".utf8)] + lines.dropFirst())
        let item = try #require(parser.items.first { $0.id == TranscriptParser.unreadableNoticeID })
        guard case let .notice(notice) = item.content else { Issue.record("no notice"); return }
        #expect(notice.kind == .warning)
        #expect(notice.text.contains("1 line"))
        #expect(changed.contains(item))
        #expect(parser.items.contains { $0.id == "end-9" })
    }

    @Test func unknownStepTypeShowsWarning() throws {
        var parser = TranscriptParser()
        let lines = try fixtureLines("transcript_full")
        let unknown = [
            Data(#"{"step_index": 90, "type": "BROWSER_ACTION", "status": "DONE"}"#.utf8),
            Data(#"{"step_index": 91, "type": "BROWSER_ACTION", "status": "DONE"}"#.utf8),
            Data(#"{"step_index": 92, "status": "DONE"}"#.utf8),
        ]
        let changed = parser.consume(lines + unknown)
        let item = try #require(parser.items.first { $0.id == TranscriptParser.unknownStepsNoticeID })
        guard case let .notice(notice) = item.content else { Issue.record("no notice"); return }
        #expect(notice.kind == .warning)
        #expect(notice.text.contains("3 steps"))
        #expect(notice.text.contains("BROWSER_ACTION"))
        #expect(notice.text.contains("no type"))
        #expect(changed.contains(item))
    }

    @Test func mapsToolTurnOfFixture() throws {
        var parser = TranscriptParser()
        _ = parser.consume(try fixtureLines("transcript_full"))
        let items = parser.items
        #expect(items.map(\.id) == ["step-0", "tool-2", "tool-4", "tool-6", "tool-8", "step-9", "end-9"])
        guard case let .userPrompt(prompt) = items[0].content else { Issue.record("no prompt"); return }
        #expect(prompt.parts == [.typed(
            "Create a file notes.txt containing the line alpha. Then use an edit to change alpha to beta. Then read the file. Then run the shell command ls -l and reply done."
        )])

        let write = try tool(items, "tool-2")
        #expect(write.kind == .edit([FileChange(path: "/tmp/agylab/ws/notes.txt", patch: .write("alpha\n"))]))
        #expect(write.status == .completed)
        #expect(write.output == "Created file.")

        let edit = try tool(items, "tool-4")
        guard case let .edit(changes) = edit.kind, case .replace = changes.first?.patch else {
            Issue.record("edit_file without replacement: \(edit.kind)")
            return
        }
        #expect(try tool(items, "tool-6").kind == .read(paths: ["/tmp/agylab/ws/notes.txt"]))

        let command = try tool(items, "tool-8")
        guard case let .command(run) = command.kind else { Issue.record("no command"); return }
        #expect(run.command == "ls -l")
        #expect(run.exitCode == 0)
        #expect(command.output?.contains("notes.txt") == true)
        #expect(command.output?.contains("Command output") == false)

        #expect(items[5].content == .assistantText("done"))
        #expect(items[5].model == "gemini-4-hydrogen-high")
        #expect(items[6].content == .turnEnded(TurnEnd()))
    }

    @Test func mapsDenialErrorsAndCancel() throws {
        var parser = TranscriptParser()
        _ = parser.consume(try fixtureLines("transcript"))
        let items = parser.items

        let denied = try tool(items, "tool-2")
        #expect(denied.status == .declined)
        // The transcript records arguments as JSON-encoded strings.
        #expect(denied.summary.hasPrefix("printenv ANTIGRAVITY_CSRF_TOKEN"))
        #expect(denied.input["WaitMsBeforeAsync"] == .string("5000"))

        let notices = items.compactMap { item -> Notice? in
            if case let .notice(notice) = item.content { notice } else { nil }
        }
        #expect(notices.count == 2)
        #expect(notices.first?.text.contains("HTTP 503") == true)

        #expect(try tool(items, "tool-8").status == .completed)
        #expect(try tool(items, "tool-14").status == .interrupted)
        #expect(items.last?.content == .turnEnded(TurnEnd(outcome: .interrupted)))
    }

    @Test func incrementalReadsKeepIdsAndReportChanges() throws {
        let lines = try fixtureLines("transcript_full")
        var whole = TranscriptParser()
        _ = whole.consume(lines)

        var parser = TranscriptParser()
        _ = parser.consume(Array(lines[0...7]))
        // The planner step of the command is written before its result: the tool runs.
        #expect(try tool(parser.items, "tool-8").status == .running)
        let changed = parser.consume(Array(lines[8...]))
        #expect(changed.map(\.id) == ["tool-8", "step-9", "end-9"])
        #expect(parser.items == whole.items)
    }

    @Test func newPromptInterruptsToolsWithoutResult() {
        let lines = [
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nfirst\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"Considering","tool_calls":[{"name":"run_command","args":{"CommandLine":"sleep 9"}}]}"#,
            #"{"step_index":3,"type":"USER_INPUT","status":"DONE","content":"second"}"#,
        ].map { Data($0.utf8) }
        var parser = TranscriptParser()
        _ = parser.consume(lines)
        #expect(parser.items.map(\.id) == ["step-0", "step-1-thinking", "tool-2", "step-3"])
        #expect(parser.items[1].content == .reasoning(Reasoning(text: "Considering")))
        guard case let .tool(tool) = parser.items[2].content else { Issue.record("no tool"); return }
        #expect(tool.status == .interrupted)
        #expect(parser.items[3].content == .userPrompt(UserPrompt(parts: [.typed("second")])))
    }
}

enum ParserTestError: Error {
    case notATool(String)
}
