@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing

/// Parent transcript lines in the shapes of Claude Code 2.1.326, trimmed and anonymised.
private enum Lines {
    static func prompt(_ uuid: String, _ text: String, at time: String) -> String {
        #"{"type":"user","isSidechain":false,"message":{"role":"user","content":"\#(text)"},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func agent(_ uuid: String, call: String, description: String, background: String? = nil, at time: String) -> String {
        let flag = background.map { #","run_in_background":\#($0)"# } ?? ""
        return #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"\#(call)","name":"Agent","input":{"subagent_type":"researcher","description":"\#(description)","prompt":"Go"\#(flag)}}]},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func sendMessage(_ uuid: String, call: String, to agentID: String, at time: String) -> String {
        #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"\#(call)","name":"SendMessage","input":{"to":"\#(agentID)","summary":"More","message":"Continue"}}]},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func result(_ uuid: String, call: String, text: String, isError: Bool = false, toolUseResult: String) -> String {
        #"{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"tool_use_id":"\#(call)","type":"tool_result","is_error":\#(isError),"content":[{"type":"text","text":"\#(text)"}]}]},"uuid":"\#(uuid)","toolUseResult":\#(toolUseResult)}"#
    }

    static func launched(_ uuid: String, call: String, agentID: String) -> String {
        result(uuid, call: call, text: "Async agent launched successfully.", toolUseResult: #"{"isAsync":true,"status":"async_launched","agentId":"\#(agentID)","description":"d","outputFile":"/tmp/t/\#(agentID).output","canContinueAgent":true}"#)
    }

    static func notificationText(task: String, call: String?, status: String, summary: String) -> String {
        let callTag = call.map { "<tool-use-id>\($0)</tool-use-id>" } ?? ""
        return #"<task-notification>\n<task-id>\#(task)</task-id>\#(callTag)\n<output-file>/tmp/t/\#(task).output</output-file>\n<status>\#(status)</status>\n<summary>\#(summary)</summary>\n<result>Quoted <usage><tool_uses>999</tool_uses></usage> in the report.</result>\n<usage><subagent_tokens>98660</subagent_tokens><tool_uses>25</tool_uses><duration_ms>198500</duration_ms></usage>\n</task-notification>"#
    }

    /// Attachment form: a queued command in `task-notification` mode.
    static func queuedNotification(_ uuid: String, task: String, call: String?, status: String, summary: String, at time: String) -> String {
        #"{"type":"attachment","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"task-notification","origin":{"kind":"task-notification","producer":"session-task"},"prompt":"\#(notificationText(task: task, call: call, status: status, summary: summary))"},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    /// User form: a system-sourced user message.
    static func userNotification(_ uuid: String, task: String, call: String?, status: String, summary: String, at time: String) -> String {
        #"{"type":"user","isSidechain":false,"promptSource":"system","origin":{"kind":"task-notification"},"message":{"role":"user","content":"\#(notificationText(task: task, call: call, status: status, summary: summary))"},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func text(_ uuid: String, _ text: String, at time: String) -> String {
        #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"text","text":"\#(text)"}]},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    /// Claude Code 2.1.326 omits `pendingBackgroundAgentCount` when no background agent runs.
    static func turnEnded(_ uuid: String, pendingAgents: Int? = nil) -> String {
        let pending = pendingAgents.map { #","pendingBackgroundAgentCount":\#($0)"# } ?? ""
        return #"{"type":"system","subtype":"turn_duration","durationMs":5953,"messageCount":24\#(pending),"isSidechain":false,"uuid":"\#(uuid)","timestamp":"2026-11-17T10:00:10.041Z"}"#
    }

    /// Claude Code 2.1.346, Ctrl+C at the prompt while background agents run.
    static func agentsKilled(_ uuid: String, at time: String) -> String {
        #"{"type":"system","subtype":"agents_killed","isSidechain":false,"isMeta":false,"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func informational(_ uuid: String) -> String {
        #"{"type":"system","subtype":"informational","content":"Note","level":"info","isSidechain":false,"uuid":"\#(uuid)"}"#
    }

    static func transcript(_ lines: [String]) -> Transcript {
        Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) })
    }
}

@Suite struct SubagentTrackerTests {
    @Test func parsesBothNotificationForms() throws {
        let transcript = Lines.transcript([
            Lines.queuedNotification("n1", task: "a1", call: "toolu_1", status: "completed", summary: "Agent &quot;A&quot; finished", at: "01:00"),
            Lines.userNotification("n2", task: "a2", call: nil, status: "exploded", summary: "Agent", at: "02:00"),
        ])
        #expect(transcript.entries.isEmpty)
        let first = try #require(transcript.taskNotifications.first)
        #expect(first.taskID == "a1")
        #expect(first.toolUseID == "toolu_1")
        #expect(first.status == .completed)
        #expect(first.summary == #"Agent "A" finished"#)
        #expect(first.usage == SubagentUsage(tokens: 98_660, toolUses: 25, durationMilliseconds: 198_500))
        #expect(transcript.taskNotifications.map(\.toolUseID) == ["toolu_1", nil])
        #expect(transcript.taskNotifications.map(\.status) == [.completed, nil])
    }

    @Test func ignoresNotificationsWithoutTaskID() {
        let text = #"<task-notification><task-type>artifact-watch-lifecycle</task-type><status>completed</status></task-notification>"#
        #expect(TaskNotification(text: text, id: "n", timestamp: nil) == nil)
    }

    @Test func foregroundAgentRunsUntilItsResult() throws {
        let call = Lines.agent("a1", call: "toolu_1", description: "Explore", at: "00:00")
        let running = SubagentTracker.subagents(in: Lines.transcript([call]))
        #expect(running.map(\.state) == [.running])
        #expect(running.first?.isBackground == false)
        #expect(running.first?.entryID == "a1-0")

        let done = SubagentTracker.subagents(in: Lines.transcript([
            call,
            Lines.result("r1", call: "toolu_1", text: "Found", toolUseResult: #"{"status":"completed","agentId":"ag1","totalTokens":4000,"totalToolUseCount":7,"totalDurationMs":12000}"#),
        ]))
        let agent = try #require(done.first)
        #expect(agent.state == .completed)
        #expect(agent.agentID == "ag1")
        #expect(agent.usage == SubagentUsage(tokens: 4000, toolUses: 7, durationMilliseconds: 12000))
        #expect(agent.durationMilliseconds == 12000)
    }

    @Test func foregroundErrorFailsOrStops() {
        let failed = SubagentTracker.subagents(in: Lines.transcript([
            Lines.agent("a1", call: "toolu_1", description: "One", at: "00:00"),
            Lines.result("r1", call: "toolu_1", text: "API Error: 529 Overloaded", isError: true, toolUseResult: #""Error""#),
            Lines.agent("a2", call: "toolu_2", description: "Two", at: "00:10"),
            Lines.result("r2", call: "toolu_2", text: "[Request interrupted by user for tool use]", isError: true, toolUseResult: #""Error""#),
        ]))
        #expect(failed.map(\.state) == [.failed, .stopped])
        #expect(failed.first?.detail == "API Error: 529 Overloaded")
    }

    @Test(arguments: ["true", #""true""#])
    func backgroundAgentFinishesWithItsNotification(flag: String) throws {
        let launch = [
            Lines.agent("a1", call: "toolu_1", description: "Research", background: flag, at: "00:00"),
            Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
        ]
        let running = try #require(SubagentTracker.subagents(in: Lines.transcript(launch)).first)
        #expect(running.state == .running)
        #expect(running.isBackground)
        #expect(running.agentID == "ag1")

        let done = try #require(SubagentTracker.subagents(in: Lines.transcript(launch + [
            Lines.queuedNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "03:00"),
        ])).first)
        #expect(done.state == .completed)
        #expect(done.durationMilliseconds == 198_500)
        #expect(done.usage?.toolUses == 25)
        #expect(done.detail == nil)
    }

    @Test func notificationWithoutCallIDMatchesAgentID() throws {
        let agents = SubagentTracker.subagents(in: Lines.transcript([
            Lines.agent("a1", call: "toolu_1", description: "Review", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
            Lines.userNotification("n1", task: "ag1", call: nil, status: "killed", summary: #"Agent \"Review\" was stopped by Claude"#, at: "01:00"),
            Lines.userNotification("n2", task: "bsh1", call: nil, status: "failed", summary: "Background command failed", at: "01:10"),
        ]))
        let agent = try #require(agents.first)
        #expect(agents.count == 1)
        #expect(agent.isBackground)
        #expect(agent.state == .stopped)
        #expect(agent.detail == "was stopped by Claude")
    }

    @Test func agentsKilledStopsRunningBackgroundAgents() throws {
        let lines = [
            Lines.agent("a1", call: "toolu_1", description: "Done", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
            Lines.agent("a2", call: "toolu_2", description: "Running", background: "true", at: "00:10"),
            Lines.launched("r2", call: "toolu_2", agentID: "ag2"),
            Lines.queuedNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "01:00"),
            Lines.turnEnded("e1", pendingAgents: 1),
            Lines.agentsKilled("k1", at: "01:10"),
        ]
        var transcript = Lines.transcript(lines)
        transcript.apply(TranscriptParser.records(line: Data(lines[6].utf8)))
        #expect(transcript.agentKills.map(\.entryCount) == [3])

        let agents = SubagentTracker.subagents(in: transcript)
        #expect(agents.map(\.state) == [.completed, .stopped])
        #expect(agents[1].detail == "was stopped by user")
        #expect(agents[1].durationMilliseconds == 60000)
        #expect(agents[1].changedAt == 3)

        let later = SubagentTracker.subagents(in: Lines.transcript(lines + [
            Lines.prompt("u1", "again", at: "02:00"),
            Lines.agent("a3", call: "toolu_3", description: "Later", background: "true", at: "02:01"),
            Lines.launched("r3", call: "toolu_3", agentID: "ag3"),
        ]))
        #expect(later.map(\.state) == [.completed, .stopped, .running])
    }

    @Test func sendMessageResumesFinishedAgentUntilNextNotification() throws {
        let lines = [
            Lines.agent("a1", call: "toolu_1", description: "Impl", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
            Lines.queuedNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "01:00"),
            Lines.sendMessage("s1", call: "toolu_2", to: "ag1", at: "02:00"),
            Lines.result("r2", call: "toolu_2", text: "Sent", toolUseResult: #"{"success":true}"#),
        ]
        let resumed = try #require(SubagentTracker.subagents(in: Lines.transcript(lines)).first)
        #expect(resumed.state == .running)
        #expect(resumed.usage == nil)
        #expect(resumed.elapsedMilliseconds(at: try #require(resumed.started).addingTimeInterval(5)) == 5000)

        let again = try #require(SubagentTracker.subagents(in: Lines.transcript(lines + [
            Lines.queuedNotification("n2", task: "ag1", call: "toolu_1", status: "failed", summary: #"Agent \"Impl\" failed: boom"#, at: "03:00"),
        ])).first)
        #expect(again.state == .failed)
        #expect(again.detail == "failed: boom")
    }

    @Test func listSplitsCurrentTurnFromEarlierTurns() {
        let transcript = Lines.transcript([
            Lines.prompt("u1", "first", at: "00:00"),
            Lines.agent("a1", call: "toolu_1", description: "Old", at: "00:01"),
            Lines.result("r1", call: "toolu_1", text: "ok", toolUseResult: #"{"status":"completed","agentId":"ag1"}"#),
            Lines.agent("a2", call: "toolu_2", description: "Background", background: "true", at: "00:02"),
            Lines.launched("r2", call: "toolu_2", agentID: "ag2"),
            Lines.prompt("u2", "second", at: "01:00"),
            Lines.queuedNotification("n1", task: "ag2", call: "toolu_2", status: "completed", summary: "Agent", at: "01:01"),
            Lines.agent("a3", call: "toolu_3", description: "Now", at: "01:02"),
        ])
        let list = SubagentTracker.list(transcript)
        #expect(list.running.map(\.description) == ["Now"])
        #expect(list.recent.map(\.description) == ["Background"])
        #expect(list.earlier.map(\.description) == ["Old"])
    }

    @Test func reapplyingNotificationsChangesNothing() {
        let lines = [
            Lines.agent("a1", call: "toolu_1", description: "R", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
            Lines.queuedNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "01:00"),
        ]
        var transcript = Lines.transcript(lines)
        let once = transcript
        transcript.apply(lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) })
        #expect(transcript == once)
    }

    @Test(arguments: [
        (#"Agent "Review" was stopped by Claude"#, "was stopped by Claude"),
        (#"Agent "A" failed: boom"#, "failed: boom"),
        ("Background command failed", "Background command failed"),
        (#"Agent "unterminated"#, #"Agent "unterminated"#),
    ])
    func reasonDropsRepeatedDescription(summary: String, reason: String) {
        #expect(SubagentTracker.reason(summary) == reason)
    }

    @Test func activityCountsDistinctCalls() {
        func call(_ id: String, _ name: String) -> TranscriptRecord {
            .entry(TranscriptEntry(id: "e-\(id)", content: .toolCall(ToolCall(id: id, name: name, summary: "s \(id)"))))
        }
        var activity = SubagentActivity()
        activity.apply([call("t1", "Grep"), call("t2", "Read")])
        activity.apply([call("t2", "Read"), .entry(TranscriptEntry(id: "x", content: .assistantText("hi")))])
        #expect(activity.toolCount == 2)
        #expect(activity.lastTool == SubagentActivity.Tool(name: "Read", summary: "s t2"))
    }

    @Test func assistantUsageGivesContextTokens() {
        func line(model: String, usage: String) -> Data {
            Data(#"{"type":"assistant","isSidechain":true,"message":{"model":"\#(model)","role":"assistant","content":[{"type":"text","text":"Hi"}]\#(usage)},"uuid":"s1"}"#.utf8)
        }
        func tokens(_ data: Data) -> [Int] {
            TranscriptParser.records(line: data, includeSidechains: true).compactMap { if case let .contextTokens(n) = $0 { n } else { nil } }
        }
        // A real run of Claude Code 2.1.326: final message with 45735 input-side and 1013 output tokens, reported total 46748.
        let usage = #","usage":{"input_tokens":2,"cache_creation_input_tokens":1210,"cache_read_input_tokens":44523,"output_tokens":1013,"server_tool_use":{"web_search_requests":0}}"#
        #expect(tokens(line(model: "claude-opus-5-5", usage: usage)) == [46748])
        #expect(tokens(line(model: "claude-opus-5-5", usage: "")).isEmpty)
        #expect(tokens(line(model: "<synthetic>", usage: #","usage":{"input_tokens":0,"output_tokens":0}"#)).isEmpty)
    }

    @Test func activityFollowsContextOfLatestAssistantMessage() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let folder = projects.appending(path: "p/s/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcripts = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20))
        let source = FileSubagentActivitySource(transcripts: transcripts, projectsDirectory: projects, pollInterval: .milliseconds(20))
        func call(_ uuid: String, read: Int, output: Int) -> String {
            #"{"type":"assistant","isSidechain":true,"agentId":"ag1","message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"t-\#(uuid)","name":"Bash","input":{"command":"ls"}}],"usage":{"input_tokens":2,"cache_creation_input_tokens":100,"cache_read_input_tokens":\#(read),"output_tokens":\#(output)}},"uuid":"\#(uuid)"}"#
        }
        let file = folder.appending(path: "agent-ag1.jsonl")
        try Data((call("s1", read: 20_000, output: 50) + "\n").utf8).write(to: file)
        var iterator = source.activity(of: SubagentReference(session: "s", toolUseID: "toolu_1", agentID: "ag1")).makeAsyncIterator()
        #expect(try #require(try await iterator.next()).contextTokens == 20_152)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((call("s2", read: 30_000, output: 400) + "\n").utf8))
        try handle.close()
        let activity = try #require(try await iterator.next())
        #expect(activity.contextTokens == 30_502)
        #expect(activity.toolCount == 2)
    }

    @Test func fileSourceResolvesAgentFromMetaFileAndFollowsItsTranscript() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let folder = projects.appending(path: "p/s/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcripts = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20))
        let source = FileSubagentActivitySource(transcripts: transcripts, projectsDirectory: projects, pollInterval: .milliseconds(20))
        var iterator = source.activity(of: SubagentReference(session: "s", toolUseID: "toolu_1")).makeAsyncIterator()

        try Data(#"{"agentType":"Explore","description":"d","toolUseId":"toolu_1","requestShape":"foreground"}"#.utf8)
            .write(to: folder.appending(path: "agent-ag1.meta.json"))
        let line = #"{"type":"assistant","isSidechain":true,"agentId":"ag1","message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"swift test"}}]},"uuid":"s1"}"#
        try Data((line + "\n").utf8).write(to: folder.appending(path: "agent-ag1.jsonl"))

        let activity = try #require(try await iterator.next())
        #expect(activity.toolCount == 1)
        #expect(activity.lastTool?.name == "Bash")
        #expect(source.agentID(session: "s", toolUseID: "toolu_1") == "ag1")
        #expect(source.agentID(session: "s", toolUseID: "toolu_other") == nil)
    }

    @Test func fileSourceStreamsSubagentTranscriptAndItsAppends() async throws {
        let projects = FileManager.default.temporaryDirectory.appending(path: "projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projects) }
        let folder = projects.appending(path: "p/s/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcripts = FileTranscriptSource(projectsDirectory: projects, pollInterval: .milliseconds(20))
        let source = FileSubagentActivitySource(transcripts: transcripts, projectsDirectory: projects, pollInterval: .milliseconds(20))
        let file = folder.appending(path: "agent-ag1.jsonl")
        let prompt = #"{"parentUuid":null,"type":"user","isSidechain":true,"agentId":"ag1","message":{"role":"user","content":"Review the fix"},"uuid":"s1"}"#
        try Data((prompt + "\n").utf8).write(to: file)
        var iterator = source.transcript(of: SubagentReference(session: "s", toolUseID: "toolu_1", agentID: "ag1")).makeAsyncIterator()

        var transcript = Transcript()
        transcript.apply(try #require(try await iterator.next()))
        #expect(transcript.entries.map(\.id) == ["s1"])

        let reply = #"{"parentUuid":"s1","type":"assistant","isSidechain":true,"agentId":"ag1","message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"text","text":"Looks good."}]},"uuid":"s2"}"#
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((reply + "\n").utf8))
        try handle.close()
        transcript.apply(try #require(try await iterator.next()))
        #expect(transcript.entries.map(\.id) == ["s1", "s2-0"])
    }
}

/// Claude Code 2.1.326 ends the main turn while background agents run and shows "Waiting for N background agents to
/// finish"; Herdr keeps reporting the pane working until the last one reports back.
@Suite struct ClaudeAgentPhaseTests {
    /// Phase of the transcript as `ClaudeSessionModel` serves it: items, subagents and compaction of the conversation.
    private func phase(working: Bool, compacting: Bool, _ transcript: Transcript) -> AgentPhase {
        var conversation = Conversation(items: ClaudeConversation.items(transcript.entries))
        conversation.apply(.subagents(SubagentTracker.subagents(in: transcript)))
        if compacting { conversation.apply(.compacting(Compacting(trigger: .manual, started: Date()))) }
        return AgentPhase(agentWorking: working, conversation: conversation)
    }

    /// Prompt, background launch, closing text, turn end naming one pending background agent.
    private static let waiting = [
        Lines.prompt("u1", "Sleep in the background", at: "00:00"),
        Lines.agent("a1", call: "toolu_1", description: "Sleep", background: "true", at: "00:01"),
        Lines.launched("r1", call: "toolu_1", agentID: "ag1"),
        Lines.text("a2", "Launched one background agent.", at: "00:02"),
        Lines.turnEnded("t1", pendingAgents: 1),
    ]

    @Test func readsPendingBackgroundAgentsOfTurnEnd() {
        let contents = Lines.transcript([Lines.turnEnded("t1", pendingAgents: 2), Lines.turnEnded("t2")]).entries.map(\.content)
        #expect(contents == [
            .turnEnded(durationMilliseconds: 5953, pendingBackgroundAgents: 2),
            .turnEnded(durationMilliseconds: 5953, pendingBackgroundAgents: 0),
        ])
    }

    @Test func workingAfterTurnEndWithPendingAgentsIsWaiting() {
        let transcript = Lines.transcript(Self.waiting)
        #expect(phase(working: true, compacting: false, transcript) == .waitingForBackgroundAgents(1))
        #expect(phase(working: true, compacting: false, Lines.transcript(Self.waiting + [Lines.informational("i1")]))
            == .waitingForBackgroundAgents(1))
    }

    @Test func idleWhenHerdrReportsNoWork() {
        #expect(phase(working: false, compacting: false, Lines.transcript(Self.waiting)) == .idle)
    }

    @Test func compactionIsWork() {
        #expect(phase(working: true, compacting: true, Lines.transcript(Self.waiting)) == .working)
        #expect(phase(working: false, compacting: true, Lines.transcript(Self.waiting)) == .working)
    }

    @Test func runningTurnIsWorking() {
        let started = Lines.transcript(Self.waiting + [Lines.prompt("u2", "Reply pong", at: "00:20")])
        #expect(phase(working: true, compacting: false, started) == .working)
        let noPending = Lines.transcript(Array(Self.waiting.dropLast()) + [Lines.turnEnded("t1")])
        #expect(phase(working: true, compacting: false, noPending) == .working)
        #expect(phase(working: true, compacting: false, Transcript()) == .working)
    }

    /// The notification of a finished background agent lands after the turn end; Herdr status decides about the rest.
    @Test func notificationAfterTurnEndCountsItsAgentDone() {
        let reported = Self.waiting + [
            Lines.userNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "01:30"),
        ]
        #expect(phase(working: true, compacting: false, Lines.transcript(reported)) == .working)

        let twoPending = Array(Self.waiting.dropLast()) + [
            Lines.agent("a3", call: "toolu_2", description: "Other", background: "true", at: "00:03"),
            Lines.launched("r2", call: "toolu_2", agentID: "ag2"),
            Lines.turnEnded("t1", pendingAgents: 2),
            Lines.userNotification("n1", task: "ag1", call: "toolu_1", status: "completed", summary: "Agent", at: "01:30"),
        ]
        #expect(phase(working: true, compacting: false, Lines.transcript(twoPending))
            == .waitingForBackgroundAgents(1))
    }
}
