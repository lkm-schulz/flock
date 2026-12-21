import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct CodexSubagentTests {
    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    private func item(_ text: String) throws -> WireItem { try json(text).decode(WireItem.self) }

    /// Root-thread notifications of the Q12 capture.
    private func rootNotifications() throws -> [(String, JSONValue)] {
        try Fixture("subagent-spawn").notifications.filter { $0.1["threadId"]?.stringValue == ThreadActivityTests.root }
    }

    @Test func spawnListsASubagentUntilItsCompletion() throws {
        var conversation = ThreadConversation()
        var lists: [[Subagent]] = []
        for (method, params) in try rootNotifications() {
            for update in conversation.handle(method: method, params: params) {
                if case let .subagents(list) = update { lists.append(list) }
            }
        }
        #expect(lists.map { $0.map(\.state) } == [[.running], [.completed]])
        let agent = try #require(conversation.conversation.subagents.first)
        #expect(agent.id == "call_5")
        #expect(agent.agentID == ThreadActivityTests.child)
        #expect(agent.description == "worker_one")
        #expect(agent.isBackground)
        #expect(agent.durationMilliseconds == 7702)
        let late = try #require(conversation.items.firstIndex { $0.id.hasPrefix("subagent-completed-") })
        #expect(agent.changedAt == late)
        let start = try #require(conversation.items.first { $0.id == "call_5" }?.tool)
        #expect(start.status == .completed)
        guard case let .subagent(call) = start.kind else { Issue.record("not a subagent tool"); return }
        #expect(call.agentID == ThreadActivityTests.child)
        #expect(call.model == "mock-model")
    }

    /// The root turn ends while the subagent still runs: its card keeps running.
    @Test func rootTurnEndLeavesTheSubagentRunning() throws {
        var conversation = ThreadConversation()
        for (method, params) in try rootNotifications() {
            if method == "item/started", params["item"]?["kind"]?.stringValue == "completed" { break }
            _ = conversation.handle(method: method, params: params)
        }
        #expect(conversation.items.last?.id.hasPrefix("turnEnd:") == true)
        #expect(conversation.items.first { $0.id == "call_5" }?.tool?.status == .running)
        #expect(conversation.conversation.subagents.map(\.state) == [.running])
    }

    /// Daemon: the closing message of the child turn becomes the report on the card of the subagent.
    @Test func childTurnClosingMessageIsTheReport() throws {
        var root = ThreadConversation()
        for (method, params) in try rootNotifications() { _ = root.handle(method: method, params: params) }
        var child = ThreadConversation()
        #expect(child.report == nil)
        for (method, params) in try Fixture("subagent-spawn").notifications
        where params["threadId"]?.stringValue == ThreadActivityTests.child {
            _ = child.handle(method: method, params: params)
        }
        let report = try #require(child.report)
        #expect(report.hasPrefix("chunk0 chunk1"))
        let updates = root.subagentReport(ThreadActivityTests.child, report)
        #expect(updates.contains { if case .upsert = $0 { true } else { false } })
        #expect(root.items.first { $0.id == "call_5" }?.tool?.output == report)
        #expect(root.subagentReport(ThreadActivityTests.child, report).isEmpty, "unchanged")
        root.clear()
        #expect(root.subagents.threadReports[ThreadActivityTests.child] == report, "kept across a reload")
    }

    @Test func threadInfoAndActivityChangeTheSubagent() throws {
        var conversation = ThreadConversation()
        for (method, params) in try rootNotifications() { _ = conversation.handle(method: method, params: params) }
        let child = ThreadActivityTests.child
        let named = conversation.subagentThread(child, CodexSubagents.ThreadInfo(nickname: "Faraday", role: "reviewer"))
        #expect(named.contains { if case let .subagents(list) = $0 { list.first?.agentType == "reviewer" } else { false } })
        guard case let .subagent(call)? = conversation.items.first(where: { $0.id == "call_5" })?.tool?.kind else {
            Issue.record("no subagent tool"); return
        }
        #expect(call.agentType == "reviewer")
        // A follow-up task runs the completed subagent again.
        _ = conversation.activeSubagents([child])
        #expect(conversation.conversation.subagents.first?.state == .running)
        #expect(conversation.items.first { $0.id == "call_5" }?.tool?.status == .running)
        _ = conversation.activeSubagents([])
        #expect(conversation.conversation.subagents.first?.state == .completed)
    }

    @Test func interruptedSubagentIsStopped() throws {
        var conversation = ThreadConversation()
        let started = #"{"type":"subAgentActivity","id":"s1","kind":"started","agentThreadId":"c1","agentPath":"/root/a","startedAtMs":1000}"#
        let stopped = #"{"type":"subAgentActivity","id":"s2","kind":"interrupted","agentThreadId":"c1","agentPath":"/root/a","startedAtMs":4000}"#
        for item in [started, stopped] {
            _ = conversation.handle(method: "item/completed", params: try json(#"{"threadId":"r","turnId":"t1","item":\#(item)}"#))
        }
        let agent = try #require(conversation.conversation.subagents.first)
        #expect(agent.state == .stopped)
        #expect(agent.durationMilliseconds == 3000)
        #expect(conversation.items.first { $0.id == "s1" }?.tool?.status == .interrupted)
        #expect(conversation.items.first { $0.id == "s2" }?.tool?.name == "Interrupted")
    }

    /// `turn/interrupt` on the child thread ends its turn with no root item (live, 0.177.4); a new child turn runs it again.
    @Test func interruptedChildTurnStopsTheSubagent() throws {
        var conversation = ThreadConversation()
        let started = #"{"type":"subAgentActivity","id":"s1","kind":"started","agentThreadId":"c1","agentPath":"/root/a","startedAtMs":1000}"#
        _ = conversation.handle(method: "item/completed", params: try json(#"{"threadId":"r","turnId":"t1","item":\#(started)}"#))
        #expect(conversation.subagentTurn("c1", interrupted: true).contains { if case .subagents = $0 { true } else { false } })
        #expect(conversation.conversation.subagents.first?.state == .stopped)
        #expect(conversation.items.first { $0.id == "s1" }?.tool?.status == .interrupted)
        _ = conversation.subagentTurn("c1", interrupted: false)
        #expect(conversation.conversation.subagents.first?.state == .running)
    }

    /// v1 multi-agent: the spawn call lists the subagent, later `agentsStates` finish it.
    @Test func v1SpawnFollowsAgentStates() throws {
        var conversation = ThreadConversation()
        let spawn = #"{"type":"collabAgentToolCall","id":"v1","tool":"spawnAgent","status":"completed","senderThreadId":"r","receiverThreadIds":["c9"],"prompt":"Check the tests\nthoroughly","agentsStates":{"c9":{"status":"running"}}}"#
        let wait = #"{"type":"collabAgentToolCall","id":"v2","tool":"wait","status":"completed","senderThreadId":"r","receiverThreadIds":["c9"],"agentsStates":{"c9":{"status":"completed"}}}"#
        _ = conversation.handle(method: "item/completed", params: try json(#"{"threadId":"r","turnId":"t1","item":\#(spawn)}"#))
        #expect(conversation.conversation.subagents.map(\.state) == [.running])
        #expect(conversation.conversation.subagents.first?.description == "Check the tests")
        _ = conversation.handle(method: "item/completed", params: try json(#"{"threadId":"r","turnId":"t1","item":\#(wait)}"#))
        #expect(conversation.conversation.subagents.map(\.state) == [.completed])
        #expect(conversation.items.first { $0.id == "v1" }?.tool?.status == .completed, "the spawn keeps the Codex status")
    }

    @Test func itemTypesOf0177MapToTheirOwnShapes() throws {
        func content(_ text: String) throws -> ConversationItem.Content { ItemMapper.content(try item(text)) }

        guard case let .notice(entered) = try content(#"{"type":"enteredReviewMode","id":"r1","review":"current changes"}"#),
              case let .notice(exited) = try content(#"{"type":"exitedReviewMode","id":"r2","review":"No findings\nmore"}"#)
        else { Issue.record("review items are no notices"); return }
        #expect(entered == Notice(kind: .review, text: "Code review started: current changes"))
        #expect(exited == Notice(kind: .review, text: "Code review finished: No findings"))

        guard case let .notice(hook) = try content(#"{"type":"hookPrompt","id":"h1","fragments":[{"hookRunId":"x","text":" Run lint \n"}]}"#)
        else { Issue.record("hook prompt is no notice"); return }
        #expect(hook.text == "Hook prompt: Run lint")

        let dynamic = try content(#"{"type":"dynamicToolCall","id":"d1","tool":"lookup","namespace":"app","arguments":{"q":"x"},"status":"completed","success":false,"contentItems":[{"type":"inputText","text":"nope"}]}"#)
        #expect(dynamic.toolUse?.name == "app.lookup")
        #expect(dynamic.toolUse?.status == .failed)
        #expect(dynamic.toolUse?.output == "nope")

        let image = try content(#"{"type":"imageGeneration","id":"i1","status":"completed","revisedPrompt":"A cat","savedPath":"/tmp/cat.png"}"#)
        #expect(image.toolUse?.summary == "A cat")
        #expect(image.toolUse?.output == "Saved to /tmp/cat.png")
        #expect(try content(#"{"type":"imageGeneration","id":"i2","status":"generating"}"#).toolUse?.status == .running)

        let sleep = ItemMapper.content(try item(#"{"type":"sleep","id":"z1","durationMs":2000,"completedAtMs":5}"#))
        #expect(sleep.toolUse?.summary == "2 s")
        #expect(sleep.toolUse?.status == .completed)

        let output = try content(#"{"type":"functionCallOutput","id":"f1","name":"exec","output":[{"type":"input_text","text":"done"}]}"#)
        #expect(output.toolUse?.name == "exec")
        #expect(output.toolUse?.output == "done")

        let messaged = try content(#"{"type":"subAgentActivity","id":"a1","kind":"interacted","agentThreadId":"c","agentPath":"/root/codex"}"#)
        #expect(messaged.toolUse?.name == "Messaged")
        #expect(messaged.toolUse?.summary == "/root/codex")
    }

    @Test func unknownActivityKindStaysGeneric() throws {
        let unknown = try item(#"{"type":"subAgentActivity","id":"a2","kind":"teleported","agentThreadId":"c","agentPath":"/r"}"#)
        guard case .unknown = unknown.body else { Issue.record("expected unknown"); return }
    }
}

@Suite struct RolloutSubagentTests {
    /// Trimmed from a 0.177.4 multi-agent session: a spawn with its role, an MCP call, a command, the final answer of
    /// the subagent and its completion.
    @Test func rolloutListsSubagentsWithRoleAndReport() throws {
        var parser = RolloutParser()
        _ = parser.consume(try Fixture.data("rollout-subagents", extension: "jsonl"))
        let (items, subagents) = parser.conversation
        let agent = try #require(subagents.first)
        #expect(subagents.count == 1)
        #expect(agent.agentType == "reviewer")
        #expect(agent.description == "worker")
        #expect(agent.state == .completed)
        #expect(agent.durationMilliseconds == 90000)
        let start = try #require(items.first { $0.id == "call_spawn" }?.tool)
        #expect(start.status == .completed)
        #expect(start.output == "All tests pass.")
        let mcp = try #require(items.first { $0.id == "exec-mcp" }?.tool)
        #expect(mcp.kind == .mcp(server: "linear", tool: "get_issue"))
        #expect(mcp.output == "issue text")
        let command = try #require(items.first { $0.id == "exec-cmd" }?.tool)
        #expect(command.kind == .search(query: "TODO", path: "src"))
        #expect(command.summary == "rg -n TODO src")
        #expect(command.output == "src/a.swift:1: TODO")
    }

    /// A subagent rollout replays the history it forked from; the forked turn neither opens nor ends a turn here.
    @Test func forkedHistoryEndsNoTurn() throws {
        var parser = RolloutParser()
        _ = parser.consume(try Fixture.data("rollout-subagent-child", extension: "jsonl"))
        let ends = parser.items.filter { if case .turnEnded = $0.content { true } else { false } }
        #expect(ends.map(\.id) == ["turnEnd:child-turn"])
        #expect(parser.openTurn == nil)
        #expect(parser.items.contains { if case let .assistantText(text) = $0.content { text == "Working on it." } else { false } })
    }
}

private extension ConversationItem.Content {
    var toolUse: ToolUse? { if case let .tool(tool) = self { tool } else { nil } }
}
