@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing
import TestSupport

@Suite struct TranscriptTests {
    @Test func pairsToolResultAndTracksMetadata() throws {
        let transcript = Transcript(records: Fixtures.transcriptRecords)
        #expect(transcript.permissionMode == .acceptEdits)
        #expect(transcript.title == "Fix the parser")
        #expect(transcript.model == "claude-opus-5-5")
        #expect(transcript.effort == .high)
        let contents = transcript.entries.map(\.content)
        #expect(contents.count == 5)
        #expect(contents[0] == .userPrompt(UserPrompt(text: "Fix the parser", imagePaths: ["/tmp/shot.png"])))
        #expect(contents[1] == .thinking(durationMilliseconds: 1200))
        guard case let .toolCall(call) = contents[2] else { Issue.record("expected tool call"); return }
        #expect(call.summary == "Run tests")
        #expect(call.result == ToolResult(content: "ok"))
        #expect(contents[3] == .assistantText("All **green**."))
        #expect(contents[4] == .turnEnded(durationMilliseconds: 6000))
    }

    @Test func pairsResultArrivingBeforeCall() {
        var transcript = Transcript()
        transcript.apply(.toolResult(toolUseID: "t", ToolResult(content: "done")))
        transcript.apply(.entry(TranscriptEntry(id: "e", content: .toolCall(ToolCall(id: "t", name: "Bash")))))
        guard case let .toolCall(call) = transcript.entries.first?.content else { Issue.record("expected call"); return }
        #expect(call.result?.content == "done")
    }

    @Test func parsesSlashCommandAndHidesInjectedText() {
        let command = #"{"type":"user","uuid":"c","message":{"content":"<command-name>/model</command-name><command-args>opus</command-args>"}}"#
        let injected = #"{"type":"user","uuid":"r","message":{"content":"<system-reminder>x</system-reminder>"}}"#
        let sidechain = #"{"type":"user","uuid":"s","isSidechain":true,"message":{"content":"hi"}}"#
        #expect(TranscriptParser.records(line: Data(command.utf8)) == [
            .entry(TranscriptEntry(id: "c", content: .slashCommand(name: "/model", arguments: "opus"))),
        ])
        #expect(TranscriptParser.records(line: Data(injected.utf8)).isEmpty)
        #expect(TranscriptParser.records(line: Data(sidechain.utf8)).isEmpty)
        #expect(TranscriptParser.records(line: Data(sidechain.utf8), includeSidechains: true).count == 1)
        #expect(TranscriptParser.records(line: Data("not json".utf8)).isEmpty)
    }
}

@Suite struct HookTests {
    @Test func answerKeepsInputAndJoinsLabels() throws {
        let input: JSONValue = ["questions": [["question": "Which?"]]]
        let output = try HookDecision.answer(["Which?": ["A", "B"]]).hookOutput(for: .question([], input: input))
        let decision = output["hookSpecificOutput"]?["decision"]
        #expect(decision?["behavior"] == "allow")
        #expect(decision?["updatedInput"]?["answers"]?["Which?"] == "A, B")
        #expect(decision?["updatedInput"]?["questions"] == input["questions"])
    }

    @Test func releaseIsEmptyAndMismatchThrows() throws {
        #expect(try HookDecision.release.hookOutput(for: .plan("p", input: [:])) == .object([:]))
        #expect(throws: ClaudeError.self) {
            try HookDecision.answer([:]).hookOutput(for: .permission(tool: "Bash", summary: "", input: [:]))
        }
    }
}

@Suite struct StatusTests {
    @Test func decodesStatuslineJSON() throws {
        let json = try JSONValue.parse(Data(#"""
        {"session_id":"s1","model":{"id":"claude-opus-5-5","display_name":"Opus"},"effort":{"level":"high"},
         "context_window":{"used_percentage":42.5,"context_window_size":200000,"total_input_tokens":1000},
         "cost":{"total_cost_usd":1.25,"total_duration_ms":60000,"total_lines_added":10},
         "workspace":{"current_dir":"/tmp/demo"},
         "rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1800000000}}}
        """#.utf8))
        let status = StatusSnapshot(statusline: json, capturedAt: Date(timeIntervalSince1970: 0))
        #expect(status.modelDisplayName == "Opus")
        #expect(status.effort == .high)
        #expect(status.contextUsedPercentage == 42.5)
        #expect(status.costUSD == 1.25)
        #expect(status.currentDirectory == "/tmp/demo")
        #expect(status.fiveHourLimit == RateLimitWindow(usedPercentage: 12, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(status.sevenDayLimit == nil)
    }

    /// The status line keeps what the statusline JSON reports, falls back to the transcript for model and effort, and
    /// shows the mode from the footer; `dontAsk` shows but is not offered.
    @Test func mapsSnapshotToSessionStatus() throws {
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        var snapshot = StatusSnapshot(
            sessionID: ClaudeSessionID(rawValue: "s1"), modelID: "claude-opus-5-5", modelDisplayName: "Opus 5.5",
            costUSD: 1.25, fiveHourLimit: RateLimitWindow(usedPercentage: 12, resetsAt: reset)
        )
        snapshot.contextRemainingPercentage = 58
        let status = ClaudeSettings.sessionStatus(snapshot, transcriptModel: "claude-sonnet-5", transcriptEffort: .low, mode: .dontAsk)
        #expect(status.settings.map(\.id) == [.model, .effort, .mode])
        #expect(status.setting(.model)?.current == "claude-opus-5-5")
        #expect(status.setting(.model)?.displayValue == "Opus 5.5")
        #expect(status.setting(.effort)?.compactValue == "low")
        #expect(status.setting(.effort)?.mayInvalidatePromptCache == true)
        let mode = try #require(status.setting(.mode)?.currentOption)
        #expect(mode.label == "Don't Ask")
        #expect(mode.style == .denyUnapproved)
        #expect(!mode.isSelectable)
        #expect(status.setting(.mode)?.options.filter(\.isSelectable).map(\.id) == PermissionMode.selectable.map(\.rawValue))
        #expect(status.sessionID == "s1")
        #expect(status.costUSD == 1.25)
        #expect(status.contextRemainingPercentage == 58)
        #expect(status.rateLimit(windowMinutes: RateLimit.fiveHours) == RateLimitWindow(usedPercentage: 12, resetsAt: reset))
        #expect(status.rateLimit(windowMinutes: RateLimit.sevenDays) == nil)

        let fromTranscript = ClaudeSettings.sessionStatus(nil, transcriptModel: "claude-sonnet-5", transcriptEffort: .high, mode: .bypassPermissions)
        #expect(fromTranscript.setting(.model)?.current == "claude-sonnet-5")
        #expect(fromTranscript.setting(.model)?.displayValue == "Sonnet 5")
        #expect(fromTranscript.setting(.effort)?.compactValue == "high")
        #expect(fromTranscript.setting(.mode)?.compactValue == "Bypass")
        #expect(fromTranscript.setting(.mode)?.displayValue == "Bypass Permissions")
    }
}

@Suite struct ModelNameTests {
    @Test(arguments: [
        ("claude-opus-5-5", "Opus 5.5"), ("claude-opus-5-5[1m]", "Opus 5.5 (1M context)"), ("claude-opus-5-5[2x]", "claude-opus-5-5[2x]"), ("claude-sonnet-5", "Sonnet 5"),
        ("claude-haiku-4-5-20251001", "Haiku 4.5"), ("claude-3-5-sonnet-20241022", "Sonnet 3.5"),
        ("claude-fable-5-2", "Fable 5.2"), ("opus", "opus"), ("gpt-5.5", "gpt-5.5"), ("claude-opus-v2", "claude-opus-v2"),
    ])
    func derivesNameFromID(id: String, name: String) {
        #expect(ClaudeSettings.modelName(of: id) == name)
    }

    @Test func prefersNamesFromClaudeCode() {
        let names = ["claude-opus-5-5": "Opus 5.5", "claude-x": "Experimental"]
        #expect(ClaudeSettings.modelName(of: "claude-x", names: names) == "Experimental")
        #expect(ClaudeSettings.modelName(of: "claude-opus-5-5[1m]", names: names) == "Opus 5.5 (1M context)")
    }
}
