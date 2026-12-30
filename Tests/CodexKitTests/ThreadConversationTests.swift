import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct ThreadConversationTests {
    private func replay(_ name: String, into conversation: inout ThreadConversation) throws {
        for (method, params) in try Fixture(name).notifications { _ = conversation.handle(method: method, params: params) }
    }

    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    private let retry = #"{"threadId":"t","turnId":"u","willRetry":true,"error":{"message":"Reconnecting... 1/5","codexErrorInfo":"serverOverloaded","additionalDetails":"Try again later"}}"#

    @Test func retryFollowsOnlyTheAffectedResponse() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "error", params: try json(retry))
        _ = chat.handle(method: "error", params: try json(retry.replacingOccurrences(of: "1/5", with: "2/5")))
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"other","item":{"type":"agentMessage","id":"a","text":""}}"#
        ))
        #expect(chat.items.count == 2)
        guard case let .notice(active) = chat.items.first?.content else { Issue.record("missing retry"); return }
        #expect(active.kind == .warning)
        #expect(active.text.contains("2/5"))
        #expect(active.text.contains("Server overloaded"))
        #expect(active.text.contains("Try again later"))
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"b","text":""}}"#
        ))
        guard case let .notice(done) = chat.items.first?.content else { Issue.record("missing recovery"); return }
        #expect(done.kind == .info)
        #expect(done.text.contains("Resolved"))
        #expect(done.text.contains("Server overloaded"))
        #expect(!done.text.contains("Reconnecting"))
        _ = chat.handle(method: "error", params: try json(retry))
        #expect(chat.items.count == 4)
    }

    @Test func backgroundOutputDoesNotResolveRetryButNewCommandDoes() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "error", params: try json(retry))
        _ = chat.handle(method: "item/commandExecution/outputDelta", params: try json(
            #"{"threadId":"t","turnId":"u","itemId":"old","delta":"output"}"#
        ))
        guard case let .notice(active) = chat.items.first?.content else { Issue.record("missing retry"); return }
        #expect(active.kind == .warning)
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"commandExecution","id":"c","command":"ls","cwd":"/","status":"inProgress","commandActions":[]}}"#
        ))
        guard case let .notice(done) = chat.items.first?.content else { Issue.record("missing recovery"); return }
        #expect(done.kind == .info)
    }

    @Test(arguments: ["completed", "interrupted", "failed"])
    func retryEndsWithTurn(_ status: String) throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "error", params: try json(retry))
        _ = chat.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"u","status":"\#(status)"}}"#
        ))
        guard case let .notice(done) = chat.items.first?.content else { Issue.record("missing outcome"); return }
        #expect(done.kind == (status == "failed" ? .apiError : .info))
        #expect(done.text.contains("Resolved") == (status == "completed"))
        #expect(!done.text.contains("Reconnecting"))
    }

    @Test func failedRetryPreservesDetailsWithoutFinalError() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "error", params: try json(
            #"{"threadId":"t","turnId":"u","willRetry":true,"error":{"message":"Reconnecting... 1/5","additionalDetails":"Connection reset"}}"#
        ))
        _ = chat.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"id":"u","status":"failed"}}"#))
        guard case let .notice(done) = chat.items.first?.content else { Issue.record("missing failure"); return }
        #expect(done.text.contains("Connection reset"))
    }

    @Test func resumedDeltaResolvesCapacityWarning() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"a","text":""}}"#
        ))
        _ = chat.handle(method: "error", params: try json(retry.replacingOccurrences(of: "serverOverloaded", with: "flexUnavailable")))
        _ = chat.handle(method: "item/agentMessage/delta", params: try json(
            #"{"threadId":"t","turnId":"u","itemId":"a","delta":"Hello"}"#
        ))
        guard case let .notice(done) = chat.items.last?.content else { Issue.record("missing recovery"); return }
        #expect(done.kind == .info)
        #expect(done.text.contains("Flex"))
    }

    @Test func terminalErrorReplacesRetry() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "error", params: try json(retry))
        _ = chat.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"u","status":"failed","error":{"message":"Failed","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":502}},"additionalDetails":"Bad gateway"}}}"#
        ))
        #expect(chat.items.count == 2)
        guard case let .notice(error) = chat.items.first?.content else { Issue.record("missing failure"); return }
        #expect(error.kind == .apiError)
        #expect(error.text.contains("502"))
        #expect(error.text.contains("Bad gateway"))
    }

    @Test func appTurnStreamsReasoningAndTextThenEnds() throws {
        var conversation = ThreadConversation()
        try replay("turn-start-app", into: &conversation)
        let contents = conversation.items.map(\.content)
        guard case let .notice(warning) = contents.first, case let .userPrompt(prompt) = contents.dropFirst().first else {
            Issue.record("expected the warning, then the prompt"); return
        }
        #expect(warning.kind == .warning)
        #expect(!prompt.text.isEmpty)
        #expect(contents.contains { if case let .reasoning(reasoning) = $0 { !reasoning.summary.isEmpty } else { false } })
        #expect(contents.contains { if case let .assistantText(text) = $0 { !text.isEmpty } else { false } })
        guard case let .turnEnded(end) = contents.last else { Issue.record("no turn end last"); return }
        #expect(end.outcome == .completed)
        #expect(conversation.activeTurnID == nil)
    }

    /// Q12: `subAgentActivity completed` arrives for the root turn after it completed; it joins that turn, which
    /// stays ended.
    @Test func itemOfAnEndedTurnJoinsThatTurn() throws {
        var conversation = ThreadConversation()
        let root = ThreadActivityTests.root
        var resets = 0
        for (method, params) in try Fixture("subagent-spawn").notifications where params["threadId"]?.stringValue == root {
            for update in conversation.handle(method: method, params: params) {
                if case .reset = update { resets += 1 }
            }
        }
        #expect(resets == 1, "only the first notification of the late item places it")
        let ids = conversation.items.map(\.id)
        let late = try #require(ids.firstIndex { $0.hasPrefix("subagent-completed-") })
        #expect(ids.last?.hasPrefix("turnEnd:") == true)
        #expect(late == ids.count - 2)
        #expect(conversation.activeTurnID == nil)
        guard case let .tool(tool) = conversation.items[late].content else { Issue.record("not a tool"); return }
        #expect(tool.status == .completed)
        let blocks = ConversationTurns.blocks(conversation.items, isWorking: false)
        #expect(!blocks.contains { if case let .work(work) = $0 { work.isRunning } else { false } })
    }

    @Test func addedFileShowsItsContent() throws {
        var conversation = ThreadConversation()
        try replay("approval-file-change-tui", into: &conversation)
        let files = conversation.items.compactMap { item -> [FileChange]? in
            if case let .tool(tool) = item.content, case let .edit(files) = tool.kind { files } else { nil }
        }
        let added = try #require(files.last?.first)
        #expect(added.operation == .add)
        #expect(added.patch == .write("patched-by-fake\n"))
    }

    @Test func deltasBuildTheStreamedText() throws {
        var conversation = ThreadConversation()
        let notifications = try Fixture("turn-typed-in-pane").notifications
        for (method, params) in notifications where method != "item/completed" {
            _ = conversation.handle(method: method, params: params)
        }
        let streamed = conversation.items.compactMap { if case let .assistantText(text) = $0.content { text } else { nil } }
        let final = notifications.first { $0.0 == "item/completed" && $0.1["item"]?["type"] == "agentMessage" }?.1["item"]?["text"]?
            .stringValue
        #expect(streamed == [try #require(final)])
    }

    @Test func streamingMessageIsProvisionalUntilCompleted() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"agentMessage","id":"m1","text":""}}"#
        ))
        _ = conversation.handle(method: "item/agentMessage/delta", params: try json(
            #"{"threadId":"t","turnId":"u1","itemId":"m1","delta":"Hel"}"#
        ))
        #expect(conversation.items.map(\.isProvisional) == [true])
        #expect(conversation.items.first?.content == .assistantText("Hel"))
        _ = conversation.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"agentMessage","id":"m1","text":"Hello","phase":"final_answer"}}"#
        ))
        let item = try #require(conversation.items.first)
        #expect(!item.isProvisional)
        #expect(item.isFinalAnswer)
        #expect(item.content == .assistantText("Hello"))
    }

    @Test func restartedResponseReplacesOnlyTheAbandonedStream() throws {
        var chat = ThreadConversation()
        var displayed = Conversation()
        func send(_ method: String, _ payload: String) throws {
            displayed.apply(chat.handle(method: method, params: try json(payload)))
        }

        try send("item/started", #"{"threadId":"t","turnId":"other","item":{"type":"agentMessage","id":"parallel","text":"Other"}}"#)
        try send("item/completed", #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"saved","text":"First note"}}"#)
        try send("item/started", #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"old","text":""}}"#)
        try send("item/agentMessage/delta", #"{"threadId":"t","turnId":"u","itemId":"old","delta":"The deployment has"}"#)
        // A transparent stream retry can start a different item without an error or completion for the first one.
        try send("item/started", #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"new","text":""}}"#)
        #expect(ConversationTurns.provisionalReplies(displayed.items).map(\.id) == ["parallel", "new"])
        try send("item/completed", #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"new","text":"The deployment has started."}}"#)
        try send("turn/completed", #"{"threadId":"t","turn":{"id":"u","status":"completed"}}"#)
        #expect(displayed.items.map(\.id) == ["parallel", "saved", "new", "turnEnd:u"])
        #expect(displayed.items == chat.items)
    }

    @Test func asyncQuestionDoesNotReplaceStreamingResponse() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"reply","text":"Checking"}}"#
        ))
        _ = chat.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"question","text":"Which?","delivery":"async","questions":[{"title":"Which?","options":null}]}}"#
        ))
        #expect(ConversationTurns.provisionalReplies(chat.items).map(\.id) == ["reply", "question"])
    }

    @Test func steerLeavesUnfinishedReplyBeforePrompt() throws {
        var conversation = ThreadConversation()
        var displayed = Conversation()
        for (method, params) in try Fixture("turn-steer").notifications {
            displayed.apply(conversation.handle(method: method, params: params))
            if displayed.items.last?.id == "msg_25", method == "item/agentMessage/delta" { break }
        }
        let partial = try #require(displayed.items.firstIndex { $0.id == "msg_21" })
        let prompt = try #require(displayed.items.lastIndex { if case .userPrompt = $0.content { true } else { false } })
        #expect(partial < prompt)
        #expect(displayed.items[partial].content == .assistantText("chunk0 c"))
        #expect(ConversationTurns.provisionalReplies(displayed.items).map(\.id) == ["msg_25"])
    }

    @Test func turnEndEndsMessageLeftWithoutCompletion() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"agentMessage","id":"m1","text":"Half"}}"#
        ))
        _ = conversation.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"interrupted"}}"#))
        #expect(conversation.items.map(\.id) == ["m1", "turnEnd:u1"])
        #expect(conversation.items.allSatisfy { !$0.isProvisional })
    }

    @Test func interruptClosesRunningToolsAndEndsTurnInterrupted() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/started", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"inProgress"}}"#))
        #expect(conversation.activeTurnID == "u1")
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"commandExecution","id":"c1","command":"sleep 9","cwd":"/","status":"inProgress","commandActions":[]}}"#
        ))
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"mcpToolCall","id":"m1","server":"s","tool":"x","status":"inProgress","arguments":{}}}"#
        ))
        let updates = conversation.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"interrupted"}}"#))
        #expect(updates.count == 2)
        let statuses = conversation.items.compactMap { if case let .tool(tool) = $0.content { tool.status } else { nil } }
        #expect(statuses == [.interrupted, .interrupted])
        guard case let .turnEnded(end) = conversation.items.last?.content else { Issue.record("no turn end"); return }
        #expect(end.outcome == .interrupted)
        #expect(conversation.activeTurnID == nil)
    }

    @Test func completedTurnLeavesBackgroundCommandsRunning() throws {
        var conversation = ThreadConversation()
        let notifications = try Fixture("command-output-delta").notifications
        let end = try #require(notifications.firstIndex { $0.0 == "turn/completed" })
        for (method, params) in notifications[...end] { _ = conversation.handle(method: method, params: params) }
        let command = conversation.items.compactMap { if case let .tool(tool) = $0.content { tool } else { nil } }.first
        #expect(command?.status == .running)
        #expect(command?.output?.isEmpty == false)
        for (method, params) in notifications[(end + 1)...] { _ = conversation.handle(method: method, params: params) }
        let finished = conversation.items.compactMap { if case let .tool(tool) = $0.content { tool } else { nil } }.first
        #expect(finished?.status == .completed)
    }

    private func command(_ status: String, extra: String = "") -> String {
        #"{"threadId":"t","turnId":"u1","item":{"type":"commandExecution","id":"c1","command":"/bin/zsh -lc 'npm run dev'","cwd":"/","processId":"51","source":"unifiedExecStartup","status":"\#(status)","commandActions":[{"type":"unknown","command":"npm run dev"}]\#(extra)}}"#
    }

    private func shells(_ updates: [ConversationUpdate]) -> [BackgroundShell]? {
        updates.compactMap { if case let .backgroundShells(shells) = $0 { shells } else { nil } }.last
    }

    private let completedTurn = #"{"threadId":"t","turn":{"id":"u1","status":"completed"}}"#

    @Test func malformedTerminalInteractionShowsWarning() throws {
        var conversation = ThreadConversation()
        let params = try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","stdin":""}"#)
        _ = conversation.handle(method: "item/commandExecution/terminalInteraction", params: params)
        #expect(conversation.items.first?.id == "decode:item/commandExecution/terminalInteraction")
    }

    @Test func terminalPollUpdatesOnlyTheRunningCommand() throws {
        var conversation = ThreadConversation()
        let method = "item/commandExecution/terminalInteraction"
        let poll = try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","processId":"51","stdin":""}"#)
        let input = try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","processId":"51","stdin":"yes"}"#)
        _ = conversation.handle(method: "item/started", params: try json(command("inProgress")))
        #expect(conversation.conversation.activeTerminal?.command == "npm run dev")
        #expect(conversation.handle(method: method, params: input).isEmpty)
        #expect(conversation.conversation.activeTerminal?.activity.lastPoll == nil)
        #expect(!conversation.handle(method: method, params: poll).isEmpty)
        #expect(conversation.conversation.activeTerminal?.activity.lastPoll != nil)
        #expect(conversation.items.map(\.id) == ["c1"])
        _ = conversation.handle(method: "item/completed", params: try json(command("completed")))
        #expect(conversation.handle(method: method, params: poll).isEmpty)
        #expect(conversation.conversation.activeTerminal == nil)
    }

    @Test func commandOutlivingItsTurnBecomesABackgroundShell() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/started", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"inProgress"}}"#))
        #expect(shells(conversation.handle(method: "item/started", params: try json(command("inProgress")))) == nil)
        let running = try #require(shells(conversation.handle(method: "turn/completed", params: try json(completedTurn))))
        #expect(conversation.conversation.activeTerminal == nil)
        #expect(running.map(\.id) == ["c1"])
        #expect(running.first?.state == .running && running.first?.taskID == "51" && running.first?.title == "npm run dev")
        #expect(shells(conversation.handle(
            method: "item/commandExecution/outputDelta", params: try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","delta":"x"}"#)
        )) == nil)
        let done = conversation.handle(method: "item/completed", params: try json(command("completed", extra: #","exitCode":0"#)))
        #expect(!done.contains { if case .reset = $0 { true } else { false } }, "the shown item updates in place")
        #expect(shells(done)?.first?.state == .completed)
        #expect(shells(done)?.first?.exitCode == 0)
        #expect(conversation.items.map(\.id) == ["c1", "turnEnd:u1"])
    }

    @Test func pollingABackgroundCommandShowsItForThePollingTurn() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(command("inProgress")))
        _ = conversation.handle(method: "turn/completed", params: try json(completedTurn))
        _ = conversation.handle(method: "turn/started", params: try json(#"{"threadId":"t","turn":{"id":"u2","status":"inProgress"}}"#))
        #expect(conversation.conversation.activeTerminal == nil)
        let poll = try json(#"{"threadId":"t","turnId":"u2","itemId":"c1","processId":"51","stdin":""}"#)
        _ = conversation.handle(method: "item/commandExecution/terminalInteraction", params: poll)
        #expect(conversation.conversation.activeTerminal?.command == "npm run dev")
        _ = conversation.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"id":"u2","status":"completed"}}"#))
        #expect(conversation.conversation.activeTerminal == nil)
    }

    @Test func commandEndingInsideItsTurnIsNoShell() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(command("inProgress")))
        _ = conversation.handle(method: "item/completed", params: try json(command("completed")))
        #expect(shells(conversation.handle(method: "turn/completed", params: try json(completedTurn))) == nil)
        #expect(conversation.conversation.backgroundShells.isEmpty)
    }

    @Test func terminatedShellEndsStoppedAndUnlistedShellIsStopped() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(command("inProgress")))
        _ = conversation.handle(method: "turn/completed", params: try json(completedTurn))
        #expect(conversation.processID(ofShell: "c1") == "51")
        #expect(conversation.terminating(["c1"]) == nil, "still running")
        let failed = conversation.handle(method: "item/completed", params: try json(command("failed", extra: #","exitCode":-1"#)))
        #expect(shells(failed)?.map(\.state) == [.stopped])

        var lost = ThreadConversation()
        _ = lost.handle(method: "item/started", params: try json(command("inProgress")))
        _ = lost.handle(method: "turn/completed", params: try json(completedTurn))
        let other = WireBackgroundTerminal(itemId: "c2", processId: "52", command: "tail -f log", cwd: "/")
        guard case let .backgroundShells(listed)? = lost.listed([other]).last else { Issue.record("no shell list"); return }
        #expect(listed.map(\.id) == ["c1", "c2"])
        #expect(listed.map(\.state) == [.stopped, .running])
        #expect(listed.last?.title == "tail -f log")
    }

    @Test func pollBeforeAttachSurvivesHistoryAndTerminalListing() throws {
        let poll = try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","processId":"51","stdin":""}"#)
        let method = "item/commandExecution/terminalInteraction"
        var conversation = ThreadConversation()
        _ = conversation.handle(method: method, params: poll)
        let item = try #require(try json(command("inProgress"))["item"])
        let turn = try JSONValue.object(["id": "u1", "status": "inProgress", "items": [item]]).decode(WireTurn.self)
        _ = conversation.loadHistory([turn], isComplete: true)
        #expect(conversation.conversation.activeTerminal?.activity.lastPoll != nil)

        var restored = try historyWithoutRunningCommand()
        _ = restored.handle(method: method, params: poll)
        let terminal = WireBackgroundTerminal(itemId: "c1", processId: "51", command: "npm run dev", cwd: "/")
        _ = restored.listed([terminal], origins: [:])
        #expect(restored.conversation.activeTerminal?.activity.lastPoll != nil)
    }

    @Test func pollSelectsTheOlderCommandAfterAttach() throws {
        var conversation = ThreadConversation(now: { Date(timeIntervalSince1970: 5) })
        let first = try #require(try json(command("inProgress", extra: #","startedAtMs":1000"#))["item"])
        let second = try #require(try json(command("inProgress", extra: #","startedAtMs":2000"#)
            .replacingOccurrences(of: "c1", with: "c2")
            .replacingOccurrences(of: "51", with: "52"))["item"])
        let turn = try JSONValue.object(["id": "u1", "status": "inProgress", "items": [first, second]]).decode(WireTurn.self)
        _ = conversation.loadHistory([turn], isComplete: true)
        #expect(conversation.conversation.activeTerminal?.activity.started == Date(timeIntervalSince1970: 2))
        let poll = try json(#"{"threadId":"t","turnId":"u1","itemId":"c1","processId":"51","stdin":""}"#)
        _ = conversation.handle(method: "item/commandExecution/terminalInteraction", params: poll)
        #expect(conversation.conversation.activeTerminal?.activity.started == Date(timeIntervalSince1970: 1))
        #expect(conversation.conversation.activeTerminal?.activity.lastPoll == Date(timeIntervalSince1970: 5))
    }

    @Test func historyAdoptsCommandsRunningInEndedTurns() throws {
        var conversation = ThreadConversation()
        let item = try #require(try json(command("inProgress"))["item"])
        let turn = try JSONValue.object(["id": "u1", "status": "completed", "items": [item]]).decode(WireTurn.self)
        let updates = conversation.loadHistory([turn], isComplete: true)
        #expect(shells(updates)?.map(\.state) == [.running])
        #expect(conversation.items.map(\.id) == ["c1", "turnEnd:u1"])
    }

    /// Two ended turns as `thread/turns/list` returns them while the command `c1` of `u1` still runs: without it.
    private func historyWithoutRunningCommand() throws -> ThreadConversation {
        var conversation = ThreadConversation()
        func turn(_ id: String) throws -> WireTurn {
            try json(#"""
            {"id":"\#(id)","status":"completed","durationMs":1200,"items":[
              {"type":"userMessage","id":"p-\#(id)","content":[{"type":"text","text":"go"}]},
              {"type":"agentMessage","id":"m-\#(id)","text":"started"}]}
            """#).decode(WireTurn.self)
        }
        _ = conversation.loadHistory([try turn("u2"), try turn("u1")], isComplete: true)
        return conversation
    }

    @Test func newerCommandOutranksHistoryAndLateShellCompletion() throws {
        var conversation = try historyWithoutRunningCommand()
        var status = SessionStatus()
        _ = conversation.listed([.init(itemId: "c1", processId: "51", command: "npm run dev", cwd: "/")])
        conversation.applyActivity(to: &status, older: true)
        let live = try json(#"""
        {"threadId":"t","turnId":"u3","item":{"type":"commandExecution","id":"c2","command":"pwd","cwd":"/topic"}}
        """#)
        _ = conversation.handle(method: "item/started", params: live)
        conversation.applyActivity(to: &status)
        let older = try json(#"""
        {"id":"u0","status":"completed","items":[{"type":"commandExecution","id":"c0","command":"pwd","cwd":"/old"}]}
        """#).decode(WireTurn.self)
        _ = conversation.loadHistory([older], isComplete: true)
        conversation.applyActivity(to: &status, older: true)
        #expect(status.recentDirectories == ["/topic", "/", "/old"])
        _ = conversation.handle(method: "item/completed", params: try json(command("completed")))
        conversation.applyActivity(to: &status)
        #expect(status.recentDirectories == ["/topic", "/", "/old"])
    }

    @Test func onlyCompletedAbsoluteFileChangesContributeActivity() throws {
        var conversation = ThreadConversation()
        var status = SessionStatus()
        let older = try json(#"""
        {"id":"u0","status":"completed","items":[
          {"type":"fileChange","id":"f1","status":"completed","changes":[
            {"path":"/old/file","kind":{"type":"update","move_path":"/new/file"}},
            {"path":"relative/file","kind":{"type":"add"}}]},
          {"type":"fileChange","id":"f2","status":"declined","changes":[{"path":"/declined/file","kind":{"type":"add"}}]}]}
        """#).decode(WireTurn.self)
        _ = conversation.loadHistory([older], isComplete: true)
        conversation.applyActivity(to: &status, older: true)
        #expect(status.recentDirectories == ["/new", "/old"])
    }

    @Test func listedShellWithoutHistoryItemShowsInItsTurn() throws {
        var conversation = try historyWithoutRunningCommand()
        let terminal = WireBackgroundTerminal(itemId: "c1", processId: "51", command: "npm run dev", cwd: "/")
        let updates = conversation.listed([terminal], origins: ["c1": .init(turnID: "u1", started: nil)])
        #expect(updates.contains { if case .reset = $0 { true } else { false } })
        #expect(shells(updates)?.map(\.state) == [.running])
        #expect(conversation.items.map(\.id) == ["p-u1", "c1", "m-u1", "turnEnd:u1", "p-u2", "m-u2", "turnEnd:u2"])
        let blocks = ConversationTurns.blocks(conversation.items, isWorking: false)
        guard case let .work(work) = blocks[1] else { Issue.record("no fold row for the ended turn"); return }
        #expect(work.tools.map(\.id) == ["c1"] && work.tools.first?.status == .running && work.durationMilliseconds == 1200)

        #expect(conversation.listed([terminal], origins: [:]).isEmpty, "placed once")
        let done = conversation.handle(method: "item/completed", params: try json(command("completed", extra: #","exitCode":0"#)))
        #expect(!done.contains { if case .reset = $0 { true } else { false } }, "the placed item updates in place")
        #expect(conversation.items.map(\.id) == ["p-u1", "c1", "m-u1", "turnEnd:u1", "p-u2", "m-u2", "turnEnd:u2"])
    }

    @Test func listedShellWithoutKnownTurnMovesToItsTurnAtCompletion() throws {
        var conversation = try historyWithoutRunningCommand()
        let terminal = WireBackgroundTerminal(itemId: "c1", processId: "51", command: "npm run dev", cwd: "/")
        _ = conversation.listed([terminal])
        #expect(conversation.items.map(\.id) == ["p-u1", "m-u1", "turnEnd:u1", "p-u2", "c1", "m-u2", "turnEnd:u2"])
        _ = conversation.handle(method: "item/completed", params: try json(command("completed", extra: #","exitCode":0"#)))
        #expect(conversation.items.map(\.id) == ["p-u1", "c1", "m-u1", "turnEnd:u1", "p-u2", "m-u2", "turnEnd:u2"])
        #expect(conversation.items.compactMap(\.tool).first?.status == .completed)
    }

    @Test func rolloutNamesTheTurnOfACall() {
        let lines = [
            #"{"timestamp":"2026-12-15T13:56:39.000Z","type":"turn_context","payload":{"turn_id":"u1"}}"#,
            #"{"timestamp":"2026-12-15T13:56:39.862Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","internal_chat_message_metadata_passthrough":{"turn_id":"u1"}}}"#,
            #"{"timestamp":"2026-12-15T13:57:00.000Z","type":"turn_context","payload":{"turn_id":"u2"}}"#,
            #"{"timestamp":"2026-12-15T13:57:01.000Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c2"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c3"}}"#,
        ]
        let origins = RolloutCallOrigins.origins(of: ["c1", "c2", "c3"], in: Data(lines.joined(separator: "\n").utf8))
        #expect(origins["c1"]?.turnID == "u1")
        #expect(origins["c1"]?.started == Date(timeIntervalSince1970: 1_797_342_999.862))
        #expect(origins["c2"]?.turnID == "u2", "turn of the latest turn context")
        #expect(origins["c3"] == nil)
    }

    @Test func failedTurnAddsErrorNotice() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"u1","status":"failed","error":{"message":"quota exceeded"}}}"#
        ))
        #expect(conversation.items.map(\.id) == ["error:u1", "turnEnd:u1"])
    }

    @Test func steerKeepsBothPromptsInOneTurn() throws {
        var conversation = ThreadConversation()
        try replay("turn-steer", into: &conversation)
        let prompts = conversation.items.filter { if case .userPrompt = $0.content { true } else { false } }
        #expect(prompts.count == 2)
        let turns = Set(prompts.compactMap { conversation.turn(of: $0.id) })
        #expect(turns.count == 1)
    }

    @Test func historyPagesPrependOlderTurnsAndKeepLiveItems() throws {
        let page = try #require(Fixture("resume-paged").result(of: "thread/turns/list")).decode(WirePage<WireTurn>.self)
        #expect(page.data.count >= 2)
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"live","item":{"type":"agentMessage","id":"live1","text":"now"}}"#
        ))
        let first = conversation.loadHistory([page.data[0]], isComplete: false).first
        guard case let .reset(items, isComplete) = first else { Issue.record("no reset"); return }
        #expect(!isComplete)
        #expect(items.last?.id == "live1")
        let second = conversation.loadHistory(Array(page.data[1...]), isComplete: true).first
        guard case let .reset(all, complete) = second else { Issue.record("no reset"); return }
        #expect(complete)
        #expect(all.last?.id == "live1")
        let firstPageIDs = (page.data[0].items ?? []).map(\.id)
        let laterIDs = (page.data[1].items ?? []).map(\.id)
        let index = { (id: String) in all.firstIndex { $0.id == id } ?? -1 }
        #expect(index(laterIDs[0]) < index(firstPageIDs[0]))
        #expect(all.contains { $0.id == "turnEnd:\(page.data[0].id)" })
        #expect(Set(all.map(\.id)).count == all.count)
    }

    @Test func onlyNewestHistoryTurnCanBecomeActive() throws {
        let stale = try json(#"{"id":"old","status":"inProgress","items":[]}"#).decode(WireTurn.self)
        let done = try json(#"{"id":"done","status":"completed","items":[]}"#).decode(WireTurn.self)
        let current = try json(#"{"id":"current","status":"inProgress","items":[]}"#).decode(WireTurn.self)
        var conversation = ThreadConversation()
        _ = conversation.loadHistory([current, done, stale], isComplete: true)
        #expect(conversation.activeTurnID == "current")

        _ = conversation.clear()
        _ = conversation.loadHistory([done], isComplete: false)
        _ = conversation.loadHistory([stale], isComplete: true)
        #expect(conversation.activeTurnID == nil)
    }

    @Test func inProgressHistoryTurnBecomesActive() throws {
        var conversation = ThreadConversation()
        let turn = try json(#"{"id":"u9","status":"inProgress","items":[]}"#).decode(WireTurn.self)
        _ = conversation.loadHistory([turn], isComplete: true)
        #expect(conversation.activeTurnID == "u9")
        #expect(conversation.items.isEmpty)
    }

    @Test(arguments: [
        "",
        #",{"type":"image","url":"data:image/png;base64,AQID"},{"type":"image","url":"data:image/jpeg;base64,?"}"#,
    ])
    func queuedImagesSurviveConfirmationAndReplay(completionImages: String) throws {
        var chat = ThreadConversation()
        let input = #"[{"type":"text","text":"hi"},{"type":"image","url":"data:image/png;base64,AQID"},{"type":"audio"},{"type":"image","url":"data:image/jpeg;base64,BA=="}]"#
        let item = #"{"type":"userMessage","id":"p","clientId":"queued","content":\#(input)}"#
        _ = chat.handle(method: "item/started", params: try json(#"{"threadId":"t","turnId":"u","item":\#(item)}"#))
        _ = chat.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"userMessage","clientId":"queued","id":"p","content":[{"type":"text","text":"hi"}\#(completionImages)]}}"#
        ))
        var history = ThreadConversation()
        let turn = try json(#"{"id":"u","status":"completed","items":[\#(item)]}"#).decode(WireTurn.self)
        _ = history.loadHistory([turn], isComplete: true)
        for items in [chat.items, history.items] {
            guard case let .userPrompt(prompt) = items.first?.content else { Issue.record("missing prompt"); continue }
            #expect(prompt.clientID == "queued")
            #expect(prompt.text == "hi")
            #expect(prompt.images == [
                InlineImage(mediaType: "image/png", data: Data([1, 2, 3])),
                InlineImage(mediaType: "image/jpeg", data: Data([4])),
            ])
            #expect(prompt.audio?.first?.index == 1)
        }
    }

    @Test func historyFillsImagesMissingFromLiveCompletion() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"userMessage","id":"p","clientId":"c","content":[{"type":"text","text":"live"}]}}"#
        ))
        let turn = try json(#"""
        {"id":"u","status":"completed","items":[{"type":"userMessage","id":"p","content":[
            {"type":"text","text":"saved"},{"type":"image","image_url":"data:image/png;base64,AQ=="}
        ]}]}
        """#).decode(WireTurn.self)
        _ = chat.loadHistory([turn], isComplete: true)
        guard case let .userPrompt(prompt) = chat.items.first?.content else { Issue.record("missing prompt"); return }
        #expect(prompt.text == "live")
        #expect(prompt.clientID == "c")
        #expect(prompt.images == [InlineImage(mediaType: "image/png", data: Data([1]))])
    }

    @Test func mixedImagesKeepFileOrderAndSkipInvalidData() throws {
        var chat = ThreadConversation()
        _ = chat.handle(method: "item/completed", params: try json(#"""
        {"threadId":"t","turnId":"u","item":{"type":"userMessage","id":"p","content":[
            {"type":"localImage","path":"/one.png"},
            {"type":"image","url":"data:image/png;base64,?"},
            {"type":"image","url":"data:image/png;base64,AQ=="},
            {"type":"local_image","path":"/two.png"}
        ]}}
        """#))
        guard case let .userPrompt(prompt) = chat.items.first?.content else { Issue.record("missing prompt"); return }
        #expect(prompt.imageAttachments == [
            .file("/one.png"), .inline(InlineImage(mediaType: "image/png", data: Data([1])), path: nil), .file("/two.png"),
        ])
    }

    @Test func latePromptCompletionKeepsClientIDAndStreamingReply() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"userMessage","id":"p","clientId":"c1","content":[{"type":"text","text":"hi","text_elements":[]}]}}"#
        ))
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"agentMessage","id":"m","text":"Hello"}}"#
        ))
        _ = conversation.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"userMessage","id":"p","content":[{"type":"text","text":"hi","text_elements":[]}]}}"#
        ))
        guard case let .userPrompt(prompt) = conversation.items.first?.content else { Issue.record("no prompt"); return }
        #expect(ConversationTurns.provisionalReplies(conversation.items).map(\.id) == ["m"])
        #expect(prompt.clientID == "c1")
    }

    @Test func planUpdateIsOneToolItemPerTurn() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/plan/updated", params: try json(
            #"{"threadId":"t","turnId":"u","plan":[{"step":"a","status":"completed"},{"step":"b","status":"inProgress"}]}"#
        ))
        _ = conversation.handle(method: "turn/plan/updated", params: try json(
            #"{"threadId":"t","turnId":"u","plan":[{"step":"a","status":"completed"},{"step":"b","status":"completed"}]}"#
        ))
        #expect(conversation.items.count == 1)
        guard case let .tool(tool) = conversation.items.first?.content else { Issue.record("no tool"); return }
        #expect(tool.status == .completed)
        #expect(tool.summary == "2/2 done")
    }

    @Test(arguments: [false, true])
    func compactionDividerAppearsOnlyAfterCompletion(threadFirst: Bool) throws {
        var conversation = ThreadConversation()
        let event = try json(#"{"threadId":"t","turnId":"u","item":{"type":"contextCompaction","id":"k"}}"#)
        _ = conversation.handle(method: "item/started", params: event)
        #expect(conversation.conversation.compacting != nil)
        #expect(conversation.items.isEmpty)

        let turn = try json(
            #"{"id":"u","status":"inProgress","items":[{"type":"contextCompaction","id":"k"}]}"#
        ).decode(WireTurn.self)
        _ = conversation.loadHistory([turn], isComplete: false)
        #expect(conversation.items.isEmpty)

        if threadFirst {
            _ = conversation.handle(method: "thread/compacted", params: event)
            #expect(conversation.conversation.compacting == nil)
            #expect(conversation.items.map(\.id) == ["k"])
        }
        _ = conversation.handle(method: "item/completed", params: event)
        #expect(conversation.conversation.compacting == nil)
        #expect(conversation.items.map(\.id) == ["k"])
    }

    @Test(arguments: ["interrupted", "failed", "completed"])
    func turnEndClearsOnlyItsPendingCompaction(status: String) throws {
        var conversation = ThreadConversation()
        var feed = Conversation()
        let event = try json(#"{"threadId":"t","turnId":"u","item":{"type":"contextCompaction","id":"k"}}"#)
        feed.apply(conversation.handle(method: "item/started", params: event))
        feed.apply(conversation.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"older","status":"completed"}}"#
        )))
        #expect(feed.compacting != nil)
        feed.apply(conversation.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"u","status":"\#(status)"}}"#
        )))
        #expect(feed.compacting == nil)
        #expect(conversation.conversation.compacting == nil)
        feed.apply(conversation.handle(method: "thread/compacted", params: event))
        #expect(!feed.items.contains { $0.id == "k" })
    }

    @Test func rootInterruptionClearsCompactionWithImplicitInnerTurn() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/started", params: try json(
            #"{"threadId":"t","turn":{"id":"inner","rootTurnId":"root","status":"inProgress"}}"#
        ))
        _ = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","item":{"type":"contextCompaction","id":"k"}}"#
        ))
        #expect(conversation.conversation.compacting != nil)
        _ = conversation.handle(method: "turn/completed", params: try json(
            #"{"threadId":"t","turn":{"id":"root","status":"interrupted"}}"#
        ))
        #expect(conversation.conversation.compacting == nil)
    }

    @Test func reconnectDuringCompactionClearsSubscriberProgress() throws {
        var conversation = ThreadConversation()
        var feed = Conversation()
        let event = try json(#"{"threadId":"t","turnId":"u","item":{"type":"contextCompaction","id":"k"}}"#)
        feed.apply(conversation.handle(method: "item/started", params: event))
        #expect(feed.compacting != nil)
        feed.apply(conversation.clear())
        let turn = try json(
            #"{"id":"u","status":"completed","items":[{"type":"contextCompaction","id":"k"}]}"#
        ).decode(WireTurn.self)
        feed.apply(conversation.loadHistory([turn], isComplete: true))
        #expect(feed.compacting == nil)
        #expect(feed.items.first?.id == "k")
    }

    @Test func warningsAndTitleAndCompaction() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "warning", params: try json(#"{"threadId":"t","message":"one"}"#))
        _ = conversation.handle(method: "warning", params: try json(#"{"threadId":"t","message":"two"}"#))
        #expect(conversation.items.map(\.id) == ["warning:1", "warning:2"])
        _ = conversation.handle(method: "thread/name/updated", params: try json(#"{"threadId":"t","threadName":"Fix tests"}"#))
        #expect(conversation.conversation.title == "Fix tests")
        let started = conversation.handle(method: "item/started", params: try json(
            #"{"threadId":"t","turnId":"u","item":{"type":"contextCompaction","id":"k"}}"#
        ))
        #expect(started.contains { if case .compacting(.some) = $0 { true } else { false } })
        _ = conversation.handle(method: "thread/compacted", params: try json(#"{"threadId":"t","turnId":"u"}"#))
        #expect(conversation.conversation.compacting == nil)
        _ = conversation.clear()
        #expect(conversation.items.isEmpty)
        #expect(conversation.conversation.title == "Fix tests")
    }

    @Test func staleHistoryPageKeepsLiveTurnEndAndItems() throws {
        var conversation = ThreadConversation()
        _ = conversation.handle(method: "turn/started", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"inProgress"}}"#))
        _ = conversation.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u1","item":{"type":"mcpToolCall","id":"m1","server":"s","tool":"x","status":"completed","arguments":{}}}"#
        ))
        _ = conversation.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"id":"u1","status":"completed"}}"#))
        let stale = try json(
            #"{"id":"u1","status":"inProgress","items":[{"type":"mcpToolCall","id":"m1","server":"s","tool":"x","status":"inProgress","arguments":{}}]}"#
        ).decode(WireTurn.self)
        _ = conversation.loadHistory([stale], isComplete: true)
        #expect(conversation.activeTurnID == nil)
        let statuses = conversation.items.compactMap { if case let .tool(tool) = $0.content { tool.status } else { nil } }
        #expect(statuses == [.completed])
        #expect(conversation.items.last?.id == "turnEnd:u1")
    }

    @Test func unreadableEventShowsAWarning() throws {
        var conversation = ThreadConversation()
        let updates = conversation.handle(method: "turn/completed", params: try json(#"{"threadId":"t","turn":{"status":7}}"#))
        guard case let .upsert(items)? = updates.first, case let .notice(notice)? = items.first?.content else {
            Issue.record("expected a notice"); return
        }
        #expect(notice.kind == .warning)
        #expect(notice.text.contains("turn/completed"))
    }

    /// `review/start`: the inner turn of a review ends with its outer turn, so a later prompt starts a turn.
    @Test(arguments: [false, true])
    func reviewInnerTurnEndsWithTheOuterTurn(resumed: Bool) throws {
        var conversation = ThreadConversation()
        let inner = try json(#"{"id":"inner","rootTurnId":"outer","status":"inProgress","items":[]}"#)
        if resumed {
            _ = conversation.loadHistory([try inner.decode(WireTurn.self)], isComplete: true)
        } else {
            _ = conversation.handle(method: "turn/started", params: ["threadId": "t", "turn": inner])
        }
        #expect(conversation.activeTurnID == "inner")
        _ = conversation.handle(method: "error", params: try json(retry.replacingOccurrences(of: #""u""#, with: #""inner""#)))
        let updates = conversation.handle(method: "turn/completed", params: try JSONValue.parse(Data(#"{"threadId":"t","turn":{"id":"outer","status":"completed","items":[]}}"#.utf8)))
        #expect(conversation.activeTurnID == nil)
        guard case let .notice(done) = conversation.items.first?.content else { Issue.record("missing recovery"); return }
        #expect(done.kind == .info)
        #expect(updates.contains { if case let .upsert(items) = $0 { items.contains { $0.id == "turnEnd:outer" } } else { false } })
    }
}
