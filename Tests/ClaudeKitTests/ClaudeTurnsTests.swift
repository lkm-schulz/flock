@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing

private func prompt(_ id: String, _ text: String = "go") -> TranscriptEntry {
    TranscriptEntry(id: id, content: .userPrompt(UserPrompt(text: text)))
}

private func text(_ id: String, _ text: String = "note", at seconds: Double? = nil) -> TranscriptEntry {
    TranscriptEntry(id: id, timestamp: seconds.map { Date(timeIntervalSince1970: $0) }, content: .assistantText(text))
}

private func bash(_ id: String, _ command: String, failed: Bool = false, done: Bool = true, at seconds: Double? = nil) -> TranscriptEntry {
    TranscriptEntry(
        id: id, timestamp: seconds.map { Date(timeIntervalSince1970: $0) },
        content: .toolCall(ToolCall(
            id: id, name: "Bash", input: ["command": .string(command)], summary: command,
            result: done ? ToolResult(content: "", isError: failed) : nil
        ))
    )
}

private func tool(_ id: String, _ name: String, _ input: JSONValue = .object([:])) -> TranscriptEntry {
    TranscriptEntry(id: id, content: .toolCall(ToolCall(id: id, name: name, input: input, result: ToolResult(content: ""))))
}

private func thinking(_ id: String, _ ms: Int?) -> TranscriptEntry {
    TranscriptEntry(id: id, content: .thinking(durationMilliseconds: ms))
}

private func ended(_ id: String, _ ms: Int) -> TranscriptEntry {
    TranscriptEntry(id: id, content: .turnEnded(durationMilliseconds: ms))
}

/// Turns of Claude Code transcripts: `ClaudeConversation.items` mapped through `ConversationTurns`.
private func turns(_ entries: [TranscriptEntry], isWorking: Bool, finishedSubagents: Set<String> = []) -> [ConversationBlock] {
    ConversationTurns.blocks(ClaudeConversation.items(entries), isWorking: isWorking, finishedSubagents: finishedSubagents)
}

struct ClaudeTurnsTests {
    @Test func finishedTurnFoldsActivityAndKeepsClosingMessages() {
        let entries = [
            prompt("u"), text("n1", "Resuming:"), bash("b1", "tools status"), thinking("t1", 1200),
            bash("b2", "tools resume"), text("f1", "Done."), text("f2", "One more thing."), ended("e", 14000),
        ]
        let blocks = turns(entries, isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-n1", "reply-f1"])
        guard case let .work(activity) = blocks[1], case let .reply(closing) = blocks[2] else {
            Issue.record("work and reply expected")
            return
        }
        #expect(closing.map(\.id) == ["f1", "f2"])
        #expect(!activity.isRunning)
        #expect(activity.title == "Worked for 14s")
        #expect(activity.summary == "2 commands · thought 1s · 1 note")
        #expect(activity.steps.map(\.id) == ["n1", "batch-b1"])
    }

    @Test func turnWithoutActivityIsOnlyAReply() {
        let blocks = turns([prompt("u"), text("a"), ended("e", 2000)], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "reply-a"])
    }

    @Test func turnEndingInToolCallHasNoReply() {
        let blocks = turns([prompt("u"), text("a"), bash("b", "ls")], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-a"])
    }

    @Test func durationFallsBackToTimestampSpan() {
        let entries = [prompt("u"), bash("b", "ls", at: 100), text("a", at: 133)]
        guard case let .work(activity) = turns(entries, isWorking: false)[1] else {
            Issue.record("work expected")
            return
        }
        #expect(activity.durationMilliseconds == 33000)
        #expect(activity.title == "Worked for 33s")
    }

    @Test func runningTurnKeepsEveryEntryInOneActivity() {
        let entries = [
            prompt("u"), bash("b1", "cd /tmp && tools show"), text("n", "New worker."), bash("b2", "git push", done: false),
        ]
        let blocks = turns(entries, isWorking: true)
        #expect(blocks.map(\.id) == ["u", "turn-b1"])
        guard case let .work(activity) = blocks[1] else {
            Issue.record("work expected")
            return
        }
        #expect(activity.isRunning)
        #expect(activity.title == "Working · 2 commands")
        #expect(activity.notes == ["New worker."])
        #expect(activity.currentTool?.id == "b2")
    }

    @Test func runningTurnIdStaysWhenActivityGrows() {
        let first = turns([prompt("u"), bash("b1", "ls", done: false)], isWorking: true)
        let later = turns([prompt("u"), bash("b1", "ls"), text("x"), ended("e", 3000)], isWorking: false)
        #expect(first.last?.id == later[1].id)
    }

    @Test func workingAfterBoundaryAddsEmptyRunningActivity() {
        let blocks = turns([prompt("u1"), text("a"), ended("e", 1000), prompt("u2")], isWorking: true)
        #expect(blocks.map(\.id) == ["u1", "reply-a", "u2", "turn-after-u2"])
        guard case let .work(activity) = blocks.last else {
            Issue.record("work expected")
            return
        }
        #expect(activity.title == "Working")
    }

    @Test func boundariesSplitTurnsAndStayVisible() {
        let notice = TranscriptEntry(id: "n", content: .notice(Notice(kind: .info, text: "")))
        let blocks = turns([prompt("u"), bash("b", "ls"), notice, prompt("q", "queued"), text("a")], isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-b", "n", "q", "reply-a"])
    }

    private func agent(_ id: String) -> TranscriptEntry {
        var call = ToolCall(id: id, name: "Task", summary: "Review", result: ToolResult(content: "ok"))
        call.subagent = SubagentInvocation(agentType: "reviewer")
        return TranscriptEntry(id: id, content: .toolCall(call))
    }

    @Test func subagentCallsSeparateCommandBatches() {
        let entries = [prompt("u"), bash("b1", "ls"), agent("s"), bash("b2", "pwd"), text("a")]
        let blocks = turns(entries, isWorking: false)
        #expect(blocks.map(\.id) == ["u", "turn-b1", "reply-a"])
        guard case let .work(activity) = blocks[1] else {
            Issue.record("work expected")
            return
        }
        #expect(activity.steps.map(\.id) == ["batch-b1", "s", "batch-b2"])
        #expect(activity.collapsedSubagents.map(\.id) == ["s"])
        #expect(activity.summary == "2 commands")
    }

    @Test func runningTurnKeepsSubagentsVisible() {
        let blocks = turns([prompt("u"), agent("s"), bash("b", "ls")], isWorking: true)
        #expect(blocks.map(\.id) == ["u", "turn-s"])
        guard case let .work(work) = blocks[1] else { Issue.record("missing work"); return }
        #expect(work.steps.map(\.id) == ["s", "batch-b"])
    }

    @Test func finishedSubagentsShareOneGroupWhenCollapsed() {
        let entries = [prompt("u"), agent("s1"), bash("b", "ls"), agent("s2"), agent("s3"), text("a")]
        let blocks = turns(entries, isWorking: false, finishedSubagents: ["s1", "s3"])
        #expect(blocks.map(\.id) == ["u", "turn-s1", "reply-a"])
        guard case let .work(work) = blocks[1] else { Issue.record("missing work"); return }
        #expect(work.collapsedSubagents.map(\.id) == ["agents-s1", "s2"])
        guard case let .finishedSubagents(group, _) = work.collapsedSubagents[0] else {
            Issue.record("subagent group expected")
            return
        }
        #expect(group.map(\.id) == ["s1", "s3"])
        // The group keeps its id when the first agent of the turn finishes last.
        let later = turns(entries, isWorking: false, finishedSubagents: ["s3"])
        guard case let .work(updated) = later[1] else { Issue.record("missing work"); return }
        #expect(updated.steps == work.steps)
        #expect(updated.collapsedSubagents.map(\.id) == ["agents-s1", "s1", "s2"])
    }
}

struct ToolBatchTests {
    private func group(_ entries: [TranscriptEntry]) -> ToolBatch {
        let work = TurnWork(items: ClaudeConversation.items(entries), isRunning: false, durationMilliseconds: nil)
        guard case let .tools(batch) = work.steps.first else { fatalError("batch expected") }
        return batch
    }

    @Test func commandsAloneListShortCommands() {
        let group = group([
            bash("1", "cd /x && export A=1 && tools logs e4"), bash("2", "rg -n foo"), bash("3", "ls"), bash("4", "pwd"),
            bash("5", "git status"),
        ])
        #expect(group.verb == "Ran")
        #expect(group.detail == "tools logs e4, rg -n foo, ls, +2")
    }

    @Test func mixedGroupNamesReadFilesAndCountsTheRest() {
        let group = group([
            tool("1", "Read", ["file_path": "/a/child.go"]), tool("2", "Grep", ["pattern": "x"]), tool("3", "Grep"),
            bash("4", "ls"), tool("5", "Read", ["file_path": "/b/child.go"]), thinking("6", 2500),
        ])
        #expect(group.verb == "Explored")
        #expect(group.detail == "child.go · 2 searches · 1 command · thought 2s")
    }

    @Test func editsAloneListFiles() {
        let group = group([tool("1", "Edit", ["file_path": "/a/Model.swift"]), tool("2", "Write", ["file_path": "/a/New.swift"])])
        #expect(group.verb == "Edited")
        #expect(group.detail == "Model.swift, New.swift")
    }

    @Test func runningAndFailureStates() {
        let group = group([bash("1", "make", failed: true), bash("2", "make test", done: false)])
        #expect(group.verb == "Running")
        #expect(group.isRunning)
        #expect(group.hasFailure)
    }
}
