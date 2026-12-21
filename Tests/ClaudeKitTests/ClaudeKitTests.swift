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

    @Test func fakeSourceYieldsHistoryThenAppends() async throws {
        let id = TranscriptID(session: Fixtures.claudeSession)
        let source = FakeTranscriptSource(initial: [id: Fixtures.transcriptRecords])
        var iterator = source.lines(id).makeAsyncIterator()
        #expect(try await iterator.next() == .snapshot(Fixtures.transcriptRecords.map { TranscriptLine(records: [$0]) }, complete: true))
        source.append([.title("New")], to: id)
        #expect(try await iterator.next() == .appended([TranscriptLine(records: [.title("New")])]))
    }
}

@Suite struct CompactionStateTests {
    let start = Date(timeIntervalSince1970: 1000)

    func started(_ trigger: CompactionTrigger? = .manual) -> CompactionState {
        var state = CompactionState(timeout: 600, idleGrace: 5)
        state.apply([.started(trigger: trigger, at: start)])
        return state
    }

    @Test func startsAndEndsWithPostCompact() {
        var state = started(.auto)
        #expect(state.current == CompactionState.Compaction(trigger: .auto, startedAt: start))
        state.apply([.finished(trigger: .auto, at: start.addingTimeInterval(6))])
        #expect(!state.isActive)
    }

    @Test func historyWithFinishedCompactionLeavesNothing() {
        var state = CompactionState()
        state.apply([.started(trigger: .manual, at: start), .finished(trigger: .manual, at: start.addingTimeInterval(5))])
        #expect(!state.isActive)
        // A finish older than the current start belongs to an earlier compaction.
        state.apply([.started(trigger: .manual, at: start.addingTimeInterval(10)), .finished(trigger: .manual, at: start)])
        #expect(state.isActive)
    }

    @Test func compactBoundaryAfterStartEnds() {
        var state = started()
        let earlier = TranscriptEntry(id: "old", timestamp: start.addingTimeInterval(-60), content: .compactBoundary(summary: nil))
        state.prune(against: [earlier])
        #expect(state.isActive)
        let boundary = TranscriptEntry(id: "new", timestamp: start.addingTimeInterval(6), content: .compactBoundary(summary: nil))
        state.prune(against: [earlier, boundary])
        #expect(!state.isActive)
    }

    @Test func agentStatusEndsCancelledCompaction() {
        // Herdr reports working only after the PreCompact hook: idle within the grace keeps the compaction.
        var state = started()
        state.update(agentWorking: false, now: start.addingTimeInterval(1))
        #expect(state.isActive)
        state.update(agentWorking: true, now: start.addingTimeInterval(2))
        // Esc (interrupt), session end or agent exit: Herdr no longer reports working.
        state.update(agentWorking: false, now: start.addingTimeInterval(3))
        #expect(!state.isActive)
    }

    @Test func idleAgentEndsReplayedCompactionAfterGrace() {
        var state = started()
        state.update(agentWorking: false, now: start.addingTimeInterval(6))
        #expect(!state.isActive)
    }

    @Test func timeoutEndsCompactionOfWorkingAgent() {
        var state = started()
        state.update(agentWorking: true, now: start.addingTimeInterval(599))
        #expect(state.isActive)
        state.update(agentWorking: true, now: start.addingTimeInterval(601))
        #expect(!state.isActive)
    }

    @Test func restartForgetsWorkingSeenBefore() {
        var state = started()
        state.update(agentWorking: true, now: start.addingTimeInterval(1))
        state.apply([.started(trigger: .auto, at: start.addingTimeInterval(20))])
        state.update(agentWorking: false, now: start.addingTimeInterval(21))
        #expect(state.current?.trigger == .auto)
    }

    @Test func decodesEventLines() {
        #expect(FileCompactionSource.decode(Data(#"{"event":"PreCompact","trigger":"auto","ts":1000}"#.utf8))
            == .started(trigger: .auto, at: start))
        #expect(FileCompactionSource.decode(Data(#"{"event":"PostCompact","trigger":null,"ts":1000}"#.utf8))
            == .finished(trigger: nil, at: start))
        #expect(FileCompactionSource.decode(Data(#"{"event":"SessionEnd","ts":1000}"#.utf8)) == nil)
        #expect(FileCompactionSource.decode(Data(#"{"event":"PreCompact"}"#.utf8)) == nil)
    }
}

@Suite struct LiveMessagesTests {
    @Test func appendsPrunesAndExpires() {
        var live = LiveMessages(unmatchedTimeout: 10)
        let start = Date(timeIntervalSince1970: 0)
        live.apply([LiveDelta(messageID: "m", text: "All "), LiveDelta(messageID: "m", text: "**green**.", isFinal: true)], now: start)
        live.apply([LiveDelta(messageID: "n", text: "orphan", isFinal: true)], now: start)
        #expect(live.messages.map(\.text) == ["All **green**.", "orphan"])
        live.prune(against: Transcript(records: Fixtures.transcriptRecords).entries)
        #expect(live.messages.map(\.id) == ["n"])
        live.expire(now: start.addingTimeInterval(11))
        #expect(live.messages.isEmpty)
    }

    /// The stream hook runs once per batch and Claude Code starts batches concurrently, so lines of one message can
    /// land out of order: observed `index` 1 (final) before `index` 0.
    @Test func joinsDeltasByIndexAndIgnoresLateDeltasOfLandedMessage() {
        var live = LiveMessages()
        let start = Date(timeIntervalSince1970: 0)
        live.apply([
            LiveDelta(messageID: "m", index: 1, text: "view.", isFinal: true),
            LiveDelta(messageID: "m", index: 0, text: "Installed build 41. Click Relaunch to see the subagent transcript "),
        ], now: start)
        #expect(live.messages.map(\.text) == ["Installed build 41. Click Relaunch to see the subagent transcript view."])
        live.prune(against: [TranscriptEntry(
            id: "a", content: .assistantText("Installed build 41. Click Relaunch to see the subagent transcript view.")
        )])
        #expect(live.messages.isEmpty)
        live.apply([LiveDelta(messageID: "m", index: 2, text: "late")], now: start)
        #expect(live.messages.isEmpty)
    }

    /// Observed: transcript entry and turn end written before the hook wrote either delta of the message, so the
    /// prune on that transcript update found no live message to drop.
    @Test func dropsMessageCompletedAfterItsTranscriptEntryLanded() {
        var live = LiveMessages()
        let start = Date(timeIntervalSince1970: 1000)
        live.prune(against: [
            TranscriptEntry(id: "a", timestamp: start, content: .assistantText("Yes.\n\nOptions: 1.")),
            TranscriptEntry(id: "e", timestamp: start, content: .turnEnded(durationMilliseconds: 1)),
        ])
        live.apply([LiveDelta(messageID: "m", index: 0, text: "Yes.\n\n", timestamp: start.addingTimeInterval(0.03))])
        #expect(live.messages.map(\.text) == ["Yes.\n\n"])
        live.apply([LiveDelta(
            messageID: "m", index: 1, text: "Options: 1.", isFinal: true, timestamp: start.addingTimeInterval(0.13)
        )])
        #expect(live.messages.isEmpty)
    }

    @Test func interruptNoticeEndsStreamingMessage() {
        var live = LiveMessages()
        let start = Date(timeIntervalSince1970: 1000)
        live.apply([LiveDelta(messageID: "cut", text: "half a sen")], now: start)
        live.prune(against: [TranscriptEntry(
            id: "i", timestamp: start.addingTimeInterval(1), content: .notice(Notice(kind: .interrupted, text: ""))
        )])
        #expect(live.messages.isEmpty)
    }

    @Test func expiresUnfinishedMessagesOnTurnEndOrIdle() {
        var live = LiveMessages(unmatchedTimeout: 10, idleTimeout: 60)
        let start = Date(timeIntervalSince1970: 1000)
        live.apply([LiveDelta(messageID: "cut", text: "interrupted")], now: start)
        live.apply([LiveDelta(messageID: "late", text: "next turn")], now: start.addingTimeInterval(5))
        live.prune(against: [TranscriptEntry(id: "e", timestamp: start.addingTimeInterval(1), content: .turnEnded(durationMilliseconds: 1))])
        #expect(live.messages.map(\.id) == ["late"])
        live.expire(now: start.addingTimeInterval(64))
        #expect(live.messages.map(\.id) == ["late"])
        live.expire(now: start.addingTimeInterval(66))
        #expect(live.messages.isEmpty)
    }

    @Test func replaysOnlyRecentUnfinishedMessages() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "stream-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970
        let lines = [
            #"{"message_id":"done","index":0,"final":true,"delta":"a","ts":\#(now)}"#,
            #"{"message_id":"stale","index":0,"final":false,"delta":"b","ts":\#(now - 600)}"#,
            #"{"message_id":"open","index":0,"final":false,"delta":"c","ts":\#(now)}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: directory.appending(path: "s.jsonl"))
        var iterator = FileLiveStreamSource(directory: directory, pollInterval: .milliseconds(10))
            .deltas(for: "s").makeAsyncIterator()
        #expect(await iterator.next()?.map(\.messageID) == ["open"])
    }

    @Test func decodesStreamLine() {
        let line = Data(#"{"message_id":"m","index":0,"final":true,"delta":"hi"}"#.utf8)
        #expect(FileLiveStreamSource.decode(line) == LiveDelta(messageID: "m", index: 0, text: "hi", isFinal: true))
    }
}

@Suite struct HookTests {
    static func requestFile(tool: String, input: JSONValue) -> JSONValue {
        ["id": "r1", "created": 100, "hook": [
            "session_id": "s1", "hook_event_name": "PermissionRequest", "tool_name": .string(tool), "tool_input": input,
        ]]
    }

    @Test func decodesQuestionRequest() throws {
        let input: JSONValue = ["questions": [[
            "question": "Which?", "header": "Pick", "multiSelect": true,
            "options": [["label": "A", "description": "first"], ["label": "B"]],
        ]]]
        let request = try #require(HookRequest(requestFile: Self.requestFile(tool: "AskUserQuestion", input: input)))
        #expect(request.sessionID == ClaudeSessionID(rawValue: "s1"))
        #expect(request.created == Date(timeIntervalSince1970: 100))
        guard case let .question(questions, _) = request.kind else { Issue.record("expected question"); return }
        #expect(questions == [HookRequest.Question(
            question: "Which?", header: "Pick", options: [.init(label: "A", description: "first"), .init(label: "B")],
            multiSelect: true
        )])
    }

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

    @Test func fakeBridgeRemovesAnsweredRequest() async throws {
        let request = HookRequest(id: "r", sessionID: "s", created: Date(), kind: .permission(tool: "Bash", summary: "", input: [:]))
        let bridge = FakeHookBridge(pending: [request])
        var iterator = bridge.requests().makeAsyncIterator()
        #expect(await iterator.next() == [request])
        try await bridge.respond(to: request, with: .allow)
        #expect(await iterator.next() == [])
        #expect(bridge.responses["r"] == .allow)
        await #expect(throws: ClaudeError.requestGone(id: "r")) { try await bridge.respond(to: request, with: .allow) }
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

@Suite struct AgentControllerTests {
    @Test func typesCommandsIntoPane() async throws {
        let input = FakeHerdrCommands()
        let controller = PaneAgentController(input: input)
        let target = AgentTarget(pane: "w1:p2")
        try await controller.setEffort(.high, for: target)
        try await controller.interrupt(target)
        try await controller.run(SlashCommand("compact"), on: target)
        #expect(input.calls == [
            .prompt("/effort high", "w1:p2"), .sendKeys([.escape], "w1:p2"), .prompt("/compact", "w1:p2"),
        ])
    }

    /// Up moves the queue into the input; Ctrl+U twice per line deletes a line and joins the next one.
    @Test func discardsQueuedPromptsByRecallingAndDeletingThem() async throws {
        let input = FakeHerdrCommands()
        let controller = PaneAgentController(input: input)
        try await controller.discardQueuedPrompts(lines: 2, of: AgentTarget(pane: "w1:p2"))
        #expect(input.calls == [.sendKeys(["up", "ctrl+u", "ctrl+u", "ctrl+u", "ctrl+u"], "w1:p2")])
    }
}
