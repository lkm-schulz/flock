import AgentKit
import Foundation
import HerdrKit
import Testing

func prompt(_ id: String, _ text: String = "Go") -> ConversationItem {
    ConversationItem(id: id, content: .userPrompt(UserPrompt(parts: [.typed(text)])))
}

func text(_ id: String, _ value: String) -> ConversationItem { ConversationItem(id: id, content: .assistantText(value)) }

func thought(_ id: String, ms: Int? = nil) -> ConversationItem {
    ConversationItem(id: id, content: .reasoning(Reasoning(durationMilliseconds: ms)))
}

func command(_ id: String, _ line: String, status: ToolUse.Status = .completed) -> ConversationItem {
    ConversationItem(id: id, content: .tool(ToolUse(id: id, name: "Bash", kind: .command(CommandRun(command: line)), status: status)))
}

func read(_ id: String, _ path: String) -> ConversationItem {
    ConversationItem(id: id, content: .tool(ToolUse(id: id, name: "Read", kind: .read(paths: [path]), status: .completed)))
}

func edit(_ id: String, _ path: String) -> ConversationItem {
    ConversationItem(id: id, content: .tool(ToolUse(id: id, name: "Edit", kind: .edit([FileChange(path: path)]), status: .completed)))
}

func agentCall(_ id: String) -> ConversationItem {
    ConversationItem(id: id, content: .tool(ToolUse(id: id, name: "Agent", kind: .subagent(SubagentCall()))))
}

func ended(_ id: String, ms: Int? = nil, pending: Int = 0) -> ConversationItem {
    ConversationItem(id: id, content: .turnEnded(TurnEnd(durationMilliseconds: ms, pendingBackgroundAgents: pending)))
}

struct ConversationReducerTests {
    @Test func resetUpsertAndRemoveKeepFirstAppearanceOrder() {
        var conversation = Conversation()
        #expect(!conversation.isComplete)
        conversation.apply(.reset([prompt("a"), text("b", "one")], isComplete: false))
        conversation.apply(.upsert([text("b", "two"), text("c", "three")]))
        #expect(conversation.items.map(\.id) == ["a", "b", "c"])
        #expect(conversation.items[1].content == .assistantText("two"))
        #expect(!conversation.isComplete)

        conversation.apply(.remove(["b"]))
        conversation.apply(.upsert([text("c", "four")]))
        #expect(conversation.items.map(\.id) == ["a", "c"])
        #expect(conversation.items[1].content == .assistantText("four"))

        conversation.apply(.reset([prompt("z")], isComplete: true))
        #expect(conversation.items.map(\.id) == ["z"])
        #expect(conversation.isComplete)
    }

    @Test func repeatedUpsertIsIdempotent() {
        var once = Conversation(items: [prompt("a")])
        once.apply(.upsert([text("b", "x")]))
        var twice = once
        twice.apply(.upsert([text("b", "x")]))
        #expect(once == twice)
    }

    @Test func appendTextGrowsTheMatchingPart() {
        var conversation = Conversation(items: [
            text("t", "Hel"), ConversationItem(id: "p", content: .plan("1.")), thought("r"), command("c", "ls"),
        ])
        conversation.apply([
            .appendText(itemID: "t", part: .assistantText, text: "lo"),
            .appendText(itemID: "p", part: .plan, text: " Ship"),
            .appendText(itemID: "r", part: .reasoningSummary, text: "Plan"),
            .appendText(itemID: "r", part: .reasoningText, text: "Raw"),
            .appendText(itemID: "c", part: .toolOutput, text: "a\n"),
            .appendText(itemID: "c", part: .toolOutput, text: "b\n"),
        ])
        #expect(conversation.items[0].content == .assistantText("Hello"))
        #expect(conversation.items[1].content == .plan("1. Ship"))
        #expect(conversation.items[2].content == .reasoning(Reasoning(summary: "Plan", text: "Raw")))
        #expect(conversation.items[3].tool?.output == "a\nb\n")
    }

    @Test func appendTextIgnoresUnknownItemsAndMismatchedParts() {
        let start = Conversation(items: [text("t", "x")])
        var conversation = start
        conversation.apply([
            .appendText(itemID: "missing", part: .assistantText, text: "y"),
            .appendText(itemID: "t", part: .toolOutput, text: "y"),
        ])
        #expect(conversation == start)
    }

    @Test func sideStateUpdatesReplaceTheirValue() {
        var conversation = Conversation()
        let started = Date(timeIntervalSince1970: 0)
        conversation.apply([
            .title("Fix"), .compacting(Compacting(trigger: .manual, started: started)),
            .subagents([Subagent(id: "s", entryID: "e", description: "Look", state: .running)]),
        ])
        #expect(conversation.title == "Fix")
        #expect(conversation.compacting?.trigger == .manual)
        #expect(conversation.subagents.map(\.id) == ["s"])
        conversation.apply([.title(nil), .compacting(nil), .subagents([])])
        #expect(conversation.title == nil && conversation.compacting == nil && conversation.subagents.isEmpty)
    }
}

struct ConversationTurnsTests {
    private func change(
        _ to: String, from: String = "low", after item: String, at seconds: Double = 0, prompts: Int = 1, duringTurn: Bool = false
    ) -> SettingChange {
        SettingChange(id: to, setting: .effort, label: "Effort", from: .init(id: from, label: from.capitalized),
                      to: .init(id: to, label: to.capitalized),
                      timestamp: Date(timeIntervalSince1970: seconds), afterItemID: item,
                      promptCount: prompts, duringTurn: duringTurn)
    }

    @Test func settingChangeFollowsItsItemWithoutSplittingATurn() {
        func ids(_ items: [ConversationItem], after item: String, isWorking: Bool = false) -> [String] {
            ConversationTurns.blocks(items, isWorking: isWorking, settingChanges: [change("high", after: item)]).map(\.id)
        }
        let turn = [prompt("u"), command("t", "ls"), command("s", "pwd"), text("a", "Hi"), ended("e")]
        #expect(ids(turn + [prompt("v")], after: "e") == ["u", "turn-t", "reply-a", "setting-high", "v"])
        #expect(ids(turn + [prompt("v")], after: "t") == ["u", "turn-t", "reply-a", "setting-high", "v"])
        #expect(ids(turn, after: "u") == ["u", "setting-high", "turn-t", "reply-a"])
        #expect(ids(Array(turn.prefix(3)), after: "t", isWorking: true) == ["u", "turn-t", "setting-high"])
        #expect(ids([prompt("u"), command("t", "ls"), prompt("v")], after: "t") == ["u", "turn-t", "setting-high", "v"])
        let notice = ConversationItem(id: "n", content: .notice(Notice(kind: .interrupted, text: "Interrupted")))
        #expect(ids([prompt("u"), notice], after: "u") == ["u", "setting-high", "n"])
    }

    @Test func settingChangeWithoutItsItemIsPlacedByTime() {
        let items = [("u", 10.0), ("v", 20.0)].map { id, seconds in
            ConversationItem(id: id, timestamp: Date(timeIntervalSince1970: seconds), content: .userPrompt(UserPrompt(text: id)))
        }
        func ids(at seconds: Double) -> [String] {
            ConversationTurns.blocks(items, isWorking: false, settingChanges: [change("high", after: "gone", at: seconds)]).map(\.id)
        }
        #expect(ids(at: 5) == ["u", "v"])
        #expect(ids(at: 15) == ["u", "setting-high", "v"])
        #expect(ids(at: 25) == ["u", "v", "setting-high"])
    }

    @Test func settingChangeBeforeTheFirstItemOfARunningTurnFollowsTheTurn() {
        let early = [change("high", after: "u", duringTurn: true)]
        #expect(ConversationTurns.blocks([prompt("u")], isWorking: true, settingChanges: early).map(\.id)
            == ["u", "turn-after-u", "setting-high"])
        let turn = [prompt("u"), command("t", "ls"), text("a", "Hi"), ended("e"), prompt("v")]
        #expect(ConversationTurns.blocks(turn, isWorking: false, settingChanges: early).map(\.id)
            == ["u", "turn-t", "reply-a", "setting-high", "v"])
        #expect(ConversationTurns.blocks([prompt("u"), prompt("v")], isWorking: false, settingChanges: early).map(\.id)
            == ["u", "setting-high", "v"])
    }

    @Test func settingChangeInAHistoryWithoutIDsAndTimestampsIsPlacedByPrompt() {
        let restored = [prompt("u"), text("a", "Hi"), prompt("v"), text("b", "Yes")]
        let live = ConversationItem(id: "w", timestamp: Date(timeIntervalSince1970: 50), content: .userPrompt(UserPrompt(text: "w")))
        let changes = [change("high", after: "gone", at: 10), change("low", from: "high", after: "lost", at: 20, prompts: 2)]
        #expect(ConversationTurns.blocks(restored + [live], isWorking: false, settingChanges: changes).map(\.id)
            == ["u", "reply-a", "setting-high", "v", "reply-b", "setting-low", "w"])
    }

    @Test func settingChangesWithoutABlockBetweenThemMerge() {
        let turn = [prompt("u"), command("t", "ls"), command("s", "pwd"), ended("e")]
        func ids(_ last: String) -> [String] {
            ConversationTurns.blocks(turn, isWorking: false, settingChanges: [
                change("high", after: "t"), change(last, from: "high", after: "s"),
            ]).map(\.id)
        }
        #expect(ids("max") == ["u", "turn-t", "setting-max"])
        #expect(ids("low") == ["u", "turn-t"])
    }

    @Test func settingChangesAfterOneItemMerge() {
        var changes: [SettingChange] = []
        changes.record(change("medium", after: "a"))
        changes.record(change("high", from: "medium", after: "a"))
        #expect(changes.map(\.text) == ["Effort changed from Low to High"])
        changes.record(change("low", from: "high", after: "b"))
        #expect(changes.map(\.to.id) == ["high", "low"])
        changes.record(change("high", from: "low", after: "b"))
        #expect(changes.map(\.to.id) == ["high"])
    }

    @Test func interruptionShowsOnceOnTheTurnOrOnItsOwn() {
        let end = ConversationItem(id: "e", content: .turnEnded(TurnEnd(outcome: .interrupted, durationMilliseconds: 4000)))
        let blocks = ConversationTurns.blocks([prompt("u"), command("t", "ls"), end, prompt("v"), text("a", "Hi"), ended("f")], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-t", "v", "reply-a"])
        guard case let .work(work) = blocks[1] else { Issue.record("no work block"); return }
        #expect(work.title == "Interrupted after 4s")
        let notice = ConversationItem(id: "n", content: .notice(Notice(kind: .interrupted, text: "Request interrupted by user")))
        let noticed = ConversationTurns.blocks([prompt("u"), command("t", "ls"), notice], isWorking: false)
        #expect(noticed.map(\.id) == ["u", "turn-t"])
        guard case let .work(stopped) = noticed[1] else { Issue.record("no work block"); return }
        #expect(stopped.isInterrupted)
        for mark in [end, notice] {
            #expect(ConversationTurns.blocks([prompt("u"), mark], isWorking: false).map(\.id) == ["u", mark.id])
            #expect(ConversationTurns.blocks([prompt("u"), text("a", "Hi"), mark], isWorking: false).map(\.id) == ["u", "reply-a", mark.id])
        }
    }

    @Test func finishedTurnFoldsWorkAndKeepsClosingReply() {
        let items = [prompt("u"), thought("r"), read("t1", "a.swift"), text("n", "Checking"), command("t2", "ls"),
                     text("x", "Done"), ended("e", ms: 33000)]
        let blocks = ConversationTurns.blocks(items, isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-r", "reply-x"])
        guard case let .work(work) = blocks[1] else { Issue.record("no work block"); return }
        #expect(work.title == "Worked for 33s")
        #expect(work.steps.map(\.id) == ["batch-r", "n", "batch-t2"])
        #expect(work.notes == ["Checking"])
        #expect(work.summary == "1 read · 1 command · thought · 1 note")
        guard case let .reply(reply) = blocks[2] else { Issue.record("no reply"); return }
        #expect(reply.map(\.id) == ["x"])
    }

    @Test func usageBelongsToTheClosingReplyOnly() {
        let usage = TurnUsage(input: 100, cachedInput: 75, cacheWrite: 5, output: 20, reasoning: 10)
        let end = ConversationItem(id: "e", content: .turnEnded(TurnEnd(usage: usage)))
        let items = [prompt("u"), command("t", "ls"), text("a", "One"), text("b", "Two"), end,
                     prompt("v"), text("c", "Three"), ended("f")]
        let blocks = ConversationTurns.blocks(items, isWorking: false)
        guard case let .reply(first) = blocks[2], case let .reply(second) = blocks.last else {
            Issue.record("Missing reply")
            return
        }
        #expect(first.map(\.usage) == [nil, usage])
        #expect(second.last?.usage == nil)
        #expect(usage.uncachedInput == 25)
        #expect(usage.cacheHitRate == 0.75)
        #expect(TurnUsage(input: 0, cachedInput: 0).cacheHitRate == nil)
        #expect(TurnUsage(input: 100).uncachedInput == nil)
        #expect(TurnUsage(input: 1, cachedInput: 2).uncachedInput == nil)
    }

    @Test func turnWithOnlyTextIsAReply() {
        let blocks = ConversationTurns.blocks([prompt("u"), text("a", "Hi")], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "reply-a"])
    }

    @Test func blankTextFormsNoReply() {
        let blocks = ConversationTurns.blocks([prompt("u"), text("a", ""), text("b", " \n"), prompt("v")], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "v"])
    }

    @Test func runningTurnHoldsEveryItemWithoutReply() {
        let items = [prompt("u"), command("t", "swift build", status: .running), text("a", "Building")]
        let blocks = ConversationTurns.blocks(items, isWorking: true)
        #expect(blocks.map(\.id) == ["u", "turn-t"])
        guard case let .work(work) = blocks[1] else { Issue.record("no work block"); return }
        #expect(work.isRunning)
        #expect(work.title == "Working · 1 command")
        #expect(work.currentTool?.id == "t")
    }

    @Test func expansionFollowsTheTurnFromEmptyThroughCompletion() {
        let start = [prompt("u")]
        let work = start + [read("t", "file")]
        let next = work + [ended("e"), prompt("next")]
        func expansionKey(_ items: [ConversationItem], running: Bool = true) -> String? {
            guard case let .work(row) = ConversationTurns.blocks(items, isWorking: running).last else { return nil }
            return row.expansionID
        }
        #expect(expansionKey(start) == expansionKey(work))
        #expect(expansionKey(start) == expansionKey(work + [ended("e")], running: false))
        #expect(expansionKey(start) != expansionKey(next))
        #expect(expansionKey(next) == expansionKey(next + [thought("thinking")]))
    }

    @Test func workingAfterBoundaryAddsEmptyRunningWork() {
        let blocks = ConversationTurns.blocks([prompt("u")], isWorking: true)
        #expect(blocks.map(\.id) == ["u", "turn-after-u"])
        // A turn end closes the turn although the agent still reports work.
        let closed = ConversationTurns.blocks([prompt("u"), text("a", "Hi"), ended("e")], isWorking: true)
        #expect(closed.map(\.id) == ["u", "reply-a", "turn-after-e"])
    }

    @Test func laterToolsAndCompletionKeepSpawnsInPlace() {
        var items = [prompt("u"), read("before", "a"), agentCall("first")]
        func steps() -> [String] {
            let blocks = ConversationTurns.blocks(items, isWorking: true, finishedSubagents: ["first"])
            #expect(blocks.map(\.id) == ["u", "turn-before"])
            guard case let .work(work) = blocks[1] else { Issue.record("missing work"); return [] }
            return work.steps.map(\.id)
        }
        #expect(steps() == ["batch-before", "first"])
        items += [read("after", "b"), text("n", "Checking"), agentCall("second"), command("last", "pwd")]
        #expect(steps() == ["batch-before", "first", "batch-after", "n", "second", "batch-last"])
    }

    @Test func collapsedPreviewNeverDisplacesAnAgent() {
        let items = [agentCall("a"), text("old", "Checking"), agentCall("b"), read("t", "test.swift")]
        let work = TurnWork(items: items, isRunning: true, durationMilliseconds: nil)
        #expect(work.subagentCalls.map(\.id) == ["a", "b"])
        #expect(work.latestNoteAfterSpawn == nil)
        let updated = TurnWork(items: items + [text("new", "Testing"), command("c", "ls")], isRunning: true, durationMilliseconds: nil)
        #expect(updated.latestNoteAfterSpawn?.id == "new")
    }

    @Test func collapsedTurnKeepsSubagentsAccessible() {
        let items = [prompt("u"), agentCall("s1"), read("t", "a.swift"), agentCall("s2"), text("a", "Both done"), ended("e")]
        let blocks = ConversationTurns.blocks(items, isWorking: false, finishedSubagents: ["s1"])
        #expect(blocks.map(\.id) == ["u", "turn-s1", "reply-a"])
        guard case let .work(work) = blocks[1] else { Issue.record("missing work"); return }
        #expect(work.steps.map(\.id) == ["s1", "batch-t", "s2"])
        #expect(work.collapsedSubagents.map(\.id) == ["agents-s1", "s2"])
        guard case let .finishedSubagents(finished, _) = work.collapsedSubagents[0] else { Issue.record("no subagent row"); return }
        #expect(finished.map(\.id) == ["s1"])
    }

    @Test func durationFallsBackToTimestampSpan() {
        let start = Date(timeIntervalSince1970: 100)
        var first = command("t1", "ls")
        first.timestamp = start
        var last = text("a", "Ok")
        last.timestamp = start.addingTimeInterval(5)
        let blocks = ConversationTurns.blocks([prompt("u"), first, last, prompt("v")], isWorking: false)
        guard case let .work(work) = blocks[1] else { Issue.record("no work block"); return }
        #expect(work.durationMilliseconds == 5000)
        #expect(blocks.map(\.id) == ["u", "turn-t1", "reply-a", "v"])
    }

    @Test func batchVerbFollowsToolKinds() {
        let commands = ToolBatch(id: "b", tools: ["swift build", "git status", "ls", "pwd"].enumerated().map {
            ToolUse(id: "\($0)", name: "Bash", kind: .command(CommandRun(command: $1)), status: .completed)
        })
        #expect(commands.verb == "Ran")
        #expect(commands.detail == "swift build, git status, ls, +1")

        let edits = ToolBatch(id: "b", tools: [edit("1", "/s/Model.swift"), edit("2", "/t/Model.swift")].compactMap(\.tool))
        #expect(edits.verb == "Edited")
        #expect(edits.detail == "Model.swift")

        let mixed = ToolBatch(id: "b", tools: [read("1", "/a/Parser.swift"), command("2", "ls"),
                                                ConversationItem(id: "3", content: .tool(ToolUse(
                                                    id: "3", name: "Grep", kind: .search(query: "x", path: nil),
                                                    status: .running)))].compactMap(\.tool))
        #expect(mixed.verb == "Exploring")
        #expect(mixed.detail == "Parser.swift · 1 search · 1 command")

        let thinking = ToolBatch(id: "b", reasoningCount: 1, reasoningMilliseconds: 9000)
        #expect(thinking.verb == "Thought")
        #expect(thinking.detail == "for 9s")
    }

    @Test func controlToolsCountAsOtherCallsAndPathlessEditsListNoName() {
        func tool(_ id: String, _ kind: ToolKind) -> ToolUse { ToolUse(id: id, name: id, kind: kind, status: .completed) }
        let control = ToolBatch(id: "b", tools: [
            tool("1", .taskList), tool("2", .skill(name: "pdf")), tool("3", .backgroundShell(taskID: "t1")), tool("4", .plan),
            tool("5", .command(CommandRun(command: "ls"))),
        ])
        #expect(control.verb == "Explored")
        #expect(control.detail == "1 command · 4 other calls")

        let pathless = ToolBatch(id: "b", tools: [tool("1", .edit([FileChange(path: "", patch: .replace(old: "a", new: "b"))]))])
        #expect(pathless.verb == "Edited")
        #expect(pathless.detail == "")
    }

    @Test func provisionalTextStaysOutOfTheTurnAndFormsTheLiveReplies() {
        let live = ConversationItem(id: "live-1", content: .assistantText("Stre"), isProvisional: true)
        let items = [prompt("u"), command("t1", "ls"), text("a", "Checking"), live]
        let blocks = ConversationTurns.blocks(items, isWorking: true)
        #expect(blocks.map(\.id) == ["u", "turn-t1"])
        guard case let .work(work) = blocks[1] else { Issue.record("no work block"); return }
        #expect(work.notes == ["Checking"])
        #expect(ConversationTurns.provisionalReplies(items) == [live])
        #expect(ConversationTurns.provisionalReplies([prompt("u"), text("a", "Done")]).isEmpty)
        // A finished turn keeps its closing reply; the provisional text still trails below it.
        let finished = ConversationTurns.blocks([prompt("u"), text("a", "Done"), ended("e"), live], isWorking: false)
        #expect(finished.map(\.id) == ["u", "reply-a"])
        // Text still streaming stays a live reply when an item of another stream lands after it.
        #expect(ConversationTurns.provisionalReplies([prompt("u"), live, command("t2", "ls")]) == [live])
    }

    @Test func finalAnswerIsTheReplyWhateverFollowsIt() {
        let answer = ConversationItem(id: "a", content: .assistantText("Answer"), isFinalAnswer: true)
        let items = [prompt("u"), text("n", "Checking"), command("t1", "ls"), answer, command("t2", "git status")]
        let finished = ConversationTurns.blocks(items + [ended("e", ms: 4000)], isWorking: false)
        #expect(finished.map(\.id) == ["u", "turn-n", "reply-a"])
        guard case let .work(work) = finished[1], case let .reply(reply) = finished[2] else { Issue.record("no work and reply"); return }
        #expect(work.notes == ["Checking"])
        #expect(work.tools.map(\.id) == ["t1", "t2"])
        #expect(reply == [answer])

        // While the turn still runs, the answer already shows as the reply below the running work.
        let running = ConversationTurns.blocks(items, isWorking: true)
        #expect(running.map(\.id) == ["u", "turn-n", "reply-a"])
        guard case let .work(live) = running[1] else { Issue.record("no work block"); return }
        #expect(live.isRunning)
        #expect(live.hasReply)
        guard case let .work(unanswered) = ConversationTurns.blocks(Array(items.prefix(3)), isWorking: true)[1] else {
            Issue.record("no work block"); return
        }
        #expect(!unanswered.hasReply)
    }
}

struct AgentPhaseTests {
    func conversation(_ items: [ConversationItem], subagents: [Subagent] = []) -> Conversation {
        var conversation = Conversation(items: items)
        conversation.apply(.subagents(subagents))
        return conversation
    }

    @Test func followsAgentWorkAndCompaction() {
        let items = [prompt("u"), text("a", "Hi")]
        #expect(AgentPhase(agentWorking: false, conversation: conversation(items)) == .idle)
        #expect(AgentPhase(agentWorking: true, conversation: conversation(items)) == .working)
        var compacting = conversation(items)
        compacting.apply(.compacting(Compacting(trigger: .auto, started: .now)))
        #expect(AgentPhase(agentWorking: false, conversation: compacting) == .working)
    }

    /// A phase the session reports replaces the Herdr status; a lost backend and a compaction still decide first.
    @Test func reportedPhaseReplacesTheAgentStatus() {
        let items = [prompt("u"), text("a", "Hi")]
        #expect(AgentPhase(agentWorking: false, conversation: conversation(items), reported: .working) == .working)
        #expect(AgentPhase(agentWorking: true, conversation: conversation(items), reported: .idle) == .idle)
        #expect(AgentPhase(agentWorking: false, conversation: conversation(items), reported: .waitingForBackgroundAgents(2))
            == .waitingForBackgroundAgents(2))
        var compacting = conversation(items)
        compacting.apply(.compacting(Compacting(trigger: .auto, started: .now)))
        #expect(AgentPhase(agentWorking: false, conversation: compacting, reported: .idle) == .working)
        let disconnected = ConversationItem(id: "d", content: .notice(Notice(kind: .disconnected, text: "Disconnected")))
        #expect(AgentPhase(agentWorking: true, conversation: conversation(items + [disconnected]), reported: .working) == .idle)
    }

    /// A lost backend ends the work the agent status still reports; later items hand the phase back to that status.
    @Test func disconnectNoticeEndsWork() {
        let disconnected = ConversationItem(id: "d", content: .notice(Notice(kind: .disconnected, text: "Disconnected")))
        let live = ConversationItem(id: "live", content: .assistantText("x"), isProvisional: true)
        #expect(AgentPhase(agentWorking: true, conversation: conversation([prompt("u"), text("a", "Hi"), disconnected, live])) == .idle)
        #expect(AgentPhase(agentWorking: true, conversation: conversation([prompt("u"), disconnected, text("a", "Hi")])) == .working)
    }

    @Test func waitsForBackgroundAgentsAfterTurnEnd() {
        let items = [prompt("u"), agentCall("s1"), agentCall("s2"), ended("e", pending: 2),
                     ConversationItem(id: "n", content: .notice(Notice(kind: .info, text: "Agent done")))]
        let done = Subagent(id: "s1", entryID: "s1", description: "A", isBackground: true, state: .completed, changedAt: 4)
        let earlier = Subagent(id: "s2", entryID: "s2", description: "B", isBackground: true, state: .completed, changedAt: 2)
        let phase = AgentPhase(agentWorking: true, conversation: conversation(items, subagents: [done, earlier]))
        #expect(phase == .waitingForBackgroundAgents(1))
        #expect(!phase.isTurnRunning)
        let all = Subagent(id: "s2", entryID: "s2", description: "B", isBackground: true, state: .completed, changedAt: 4)
        #expect(AgentPhase(agentWorking: true, conversation: conversation(items, subagents: [done, all])) == .working)
        // Live text after the turn end leaves the wait in place.
        let live = ConversationItem(id: "live", content: .assistantText("x"), isProvisional: true)
        #expect(AgentPhase(agentWorking: true, conversation: conversation(items + [live], subagents: [done, earlier]))
            == .waitingForBackgroundAgents(1))
    }
}

struct ConversationDiffTests {
    private func applied(_ old: [ConversationItem], _ new: [ConversationItem]) -> [ConversationItem] {
        var conversation = Conversation(items: old)
        conversation.apply(ConversationDiff.updates(from: old, to: new))
        return conversation.items
    }

    @Test func reloadingHistoryAfterWithdrawalKeepsPreviousReplyVisible() {
        let reply = text("answer", "Done")
        let recent = [prompt("first"), reply]
        var conversation = Conversation(items: recent + [prompt("withdrawn")], isComplete: false)
        let history = [prompt("older"), text("old", "Earlier")] + recent
        for update in ConversationUpdate.snapshotUpdates(from: conversation, to: history, isComplete: false) {
            conversation.apply(update)
            #expect(conversation.items.contains(reply))
        }
        #expect(conversation.items == history)
        #expect(!conversation.isComplete)
    }

    @Test func withdrawalWithoutReorderingOnlyRemovesPrompt() {
        let recent = [prompt("first"), text("answer", "Done")]
        let previous = Conversation(items: recent + [prompt("withdrawn")])
        #expect(ConversationUpdate.snapshotUpdates(from: previous, to: recent, isComplete: true) == [.remove(["withdrawn"])])
    }

    @Test func equalListsYieldNoUpdates() {
        let items = [prompt("p"), text("a", "Hi")]
        #expect(ConversationDiff.updates(from: items, to: items).isEmpty)
    }

    @Test func appendsSendOnlyTheTail() {
        let old = [prompt("p"), text("a", "Hi")]
        let new = old + [command("c", "ls")]
        #expect(ConversationDiff.updates(from: old, to: new) == [.upsert([command("c", "ls")])])
        #expect(applied(old, new) == new)
    }

    @Test func changedItemsInPlaceAreUpserted() {
        let old = [prompt("p"), command("c", "ls", status: .running), text("live", "Hel")]
        let new = [prompt("p"), command("c", "ls"), text("live", "Hello")]
        #expect(ConversationDiff.updates(from: old, to: new) == [.upsert([command("c", "ls"), text("live", "Hello")])])
        #expect(applied(old, new) == new)
    }

    @Test func removedItemsLeave() {
        let old = [prompt("p"), text("a", "Hi"), text("live", "Hi")]
        let new = [prompt("p"), text("a", "Hi")]
        #expect(ConversationDiff.updates(from: old, to: new) == [.remove(["live"])])
        #expect(applied(old, new) == new)
    }

    @Test func itemsBeforeAMovedItemStayAndTheRestIsAppendedAgain() {
        // A provisional item stays last: a new entry lands before it.
        let old = [prompt("p"), text("live", "Hi")]
        let new = [prompt("p"), text("a", "Hi"), text("live", "Hi, more")]
        #expect(ConversationDiff.updates(from: old, to: new) == [
            .remove(["live"]), .upsert([text("a", "Hi"), text("live", "Hi, more")]),
        ])
        #expect(applied(old, new) == new)
    }

    @Test func reorderedAndReplacedListsMatchTheNewOrder() {
        let old = [prompt("p"), text("a", "1"), text("b", "2"), text("c", "3")]
        let new = [text("c", "3"), prompt("q"), text("a", "1")]
        #expect(applied(old, new) == new)
        #expect(applied([], new) == new)
        #expect(applied(old, []) == [])
    }
}
