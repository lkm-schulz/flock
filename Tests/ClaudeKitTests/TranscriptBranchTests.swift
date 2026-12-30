@testable import ClaudeKit
import AgentKit
import Foundation
import Testing

/// Transcript of Claude Code 2.1.326 with one rewind, trimmed and anonymised.
/// The rewind to the second prompt (`n06`) leaves `n06`...`n19` in the file; the next prompt `n20` continues from the
/// turn end `n05`. Prompt `n20` repeats the restored prompt with the next one appended (the app typed on top of it).
/// Lines without uuid (`api-request`, `last-prompt`, ...) and the attachment `n02` are left out.
private enum Rewind {
    static let beforeRewind: [String] = [
        #"{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"Reply with exactly the word ALPHA1 and nothing else."},"uuid":"n00","timestamp":"2026-11-17T16:03:37.218Z"}"#,
        #"{"parentUuid":"n00","isSidechain":false,"type":"attachment","attachment":{"type":"environment"},"uuid":"n01","timestamp":"2026-11-17T16:03:37.218Z"}"#,
        #"{"parentUuid":"n02","isSidechain":false,"type":"assistant","message":{"id":"msg_eLXmzT","role":"assistant","model":"claude-haiku","content":[{"type":"text","text":"ALPHA1"}]},"uuid":"n03","timestamp":"2026-11-17T16:03:38.181Z"}"#,
        #"{"parentUuid":"n03","isSidechain":false,"type":"attachment","attachment":{"type":"prompt_snapshot"},"uuid":"n04","timestamp":"2026-11-17T16:03:38.193Z"}"#,
        #"{"parentUuid":"n04","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":990,"uuid":"n05","timestamp":"2026-11-17T16:03:38.197Z"}"#,
        #"{"parentUuid":"n05","isSidechain":false,"type":"user","message":{"role":"user","content":"Run two Bash commands in parallel. Then reply with exactly DONE2.\nReply with exactly the word GAMMA3 and nothing else."},"uuid":"n06","timestamp":"2026-11-17T16:03:38.221Z"}"#,
        #"{"parentUuid":"n06","isSidechain":false,"type":"attachment","attachment":{"type":"total_tokens_reminder"},"uuid":"n07","timestamp":"2026-11-17T16:03:38.221Z"}"#,
        #"{"parentUuid":"n07","isSidechain":false,"type":"assistant","message":{"id":"msg_MdCUn7","role":"assistant","model":"claude-haiku","content":[{"type":"thinking","thinking":"","signature":""}]},"uuid":"n08","timestamp":"2026-11-17T16:03:39.837Z"}"#,
        #"{"parentUuid":"n08","isSidechain":false,"type":"assistant","message":{"id":"msg_MdCUn7","role":"assistant","model":"claude-haiku","content":[{"type":"tool_use","id":"rJAHNq","name":"Bash","input":{"command":"echo P1"}}]},"uuid":"n09","timestamp":"2026-11-17T16:03:40.028Z"}"#,
        #"{"parentUuid":"n09","isSidechain":false,"type":"assistant","message":{"id":"msg_MdCUn7","role":"assistant","model":"claude-haiku","content":[{"type":"tool_use","id":"zNk6ha","name":"Bash","input":{"command":"echo P2"}}]},"uuid":"n10","timestamp":"2026-11-17T16:03:40.181Z"}"#,
        #"{"parentUuid":"n09","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"rJAHNq","content":"P1"}]},"uuid":"n11","timestamp":"2026-11-17T16:03:40.652Z"}"#,
        #"{"parentUuid":"n10","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"zNk6ha","content":"P2"}]},"uuid":"n12","timestamp":"2026-11-17T16:03:40.653Z"}"#,
        #"{"parentUuid":"n12","isSidechain":false,"type":"attachment","attachment":{"type":"total_tokens_reminder"},"uuid":"n13","timestamp":"2026-11-17T16:03:40.658Z"}"#,
        #"{"parentUuid":"n13","isSidechain":false,"type":"assistant","message":{"id":"msg_xmsxc2","role":"assistant","model":"claude-haiku","content":[{"type":"text","text":"GAMMA3"}]},"uuid":"n14","timestamp":"2026-11-17T16:03:41.175Z"}"#,
        #"{"parentUuid":"n14","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":2977,"uuid":"n15","timestamp":"2026-11-17T16:03:41.189Z"}"#,
        #"{"type":"permission-mode","permissionMode":"plan","sessionId":"s1"}"#,
        #"{"parentUuid":"n15","isSidechain":false,"type":"user","message":{"role":"user","content":"Reply with exactly the word DELTA4 and nothing else."},"uuid":"n16","timestamp":"2026-11-17T16:03:54.020Z"}"#,
        #"{"parentUuid":"n16","isSidechain":false,"type":"attachment","attachment":{"type":"total_tokens_reminder"},"uuid":"n17","timestamp":"2026-11-17T16:03:54.020Z"}"#,
        #"{"parentUuid":"n17","isSidechain":false,"type":"assistant","message":{"id":"msg_qGwz52","role":"assistant","model":"claude-haiku","content":[{"type":"text","text":"DELTA4"}]},"uuid":"n18","timestamp":"2026-11-17T16:03:54.793Z"}"#,
        #"{"parentUuid":"n18","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":781,"uuid":"n19","timestamp":"2026-11-17T16:03:54.799Z"}"#,
    ]

    static let afterRewind: [String] = [
        #"{"parentUuid":"n05","isSidechain":false,"type":"user","message":{"role":"user","content":"Run two Bash commands in parallel. Then reply with exactly DONE2.\nReply with exactly the word GAMMA3 and nothing else.Reply with exactly the word EPS5 and nothing else."},"uuid":"n20","timestamp":"2026-11-17T16:05:13.149Z"}"#,
        #"{"parentUuid":"n20","isSidechain":false,"type":"attachment","attachment":{"type":"total_tokens_reminder"},"uuid":"n21","timestamp":"2026-11-17T16:05:13.148Z"}"#,
        #"{"parentUuid":"n21","isSidechain":false,"type":"assistant","message":{"id":"msg_e95w8g","role":"assistant","model":"claude-haiku","content":[{"type":"tool_use","id":"CTtYBq","name":"Bash","input":{"command":"echo P1"}}]},"uuid":"n22","timestamp":"2026-11-17T16:05:13.904Z"}"#,
        #"{"parentUuid":"n22","isSidechain":false,"type":"assistant","message":{"id":"msg_e95w8g","role":"assistant","model":"claude-haiku","content":[{"type":"tool_use","id":"fUJQ8g","name":"Bash","input":{"command":"echo P2"}}]},"uuid":"n23","timestamp":"2026-11-17T16:05:14.224Z"}"#,
        #"{"parentUuid":"n22","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"CTtYBq","content":"P1"}]},"uuid":"n24","timestamp":"2026-11-17T16:05:14.878Z"}"#,
        #"{"parentUuid":"n23","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"fUJQ8g","content":"P2"}]},"uuid":"n25","timestamp":"2026-11-17T16:05:14.879Z"}"#,
        #"{"parentUuid":"n25","isSidechain":false,"type":"attachment","attachment":{"type":"total_tokens_reminder"},"uuid":"n26","timestamp":"2026-11-17T16:05:14.883Z"}"#,
        #"{"parentUuid":"n26","isSidechain":false,"type":"assistant","message":{"id":"msg_W7jzRm","role":"assistant","model":"claude-haiku","content":[{"type":"text","text":"DONE2"}]},"uuid":"n27","timestamp":"2026-11-17T16:05:15.517Z"}"#,
        #"{"parentUuid":"n27","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":2374,"uuid":"n28","timestamp":"2026-11-17T16:05:15.520Z"}"#,
    ]

    static let activeIDs = ["n00", "n03-0", "n05", "n20", "n22-0", "n23-0", "n27-0", "n28"]
}

/// Compaction shapes of Claude Code 2.1.326: the boundary has no `parentUuid`. Its `logicalParentUuid` names the
/// turn end before a manual `/compact` (`c1`); in other transcripts it names a record missing from the file (`c2`) or
/// written after the boundary (`c3`).
private enum Compaction {
    static let lines: [String] = [
        #"{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"first"},"uuid":"u1"}"#,
        #"{"parentUuid":"u1","isSidechain":false,"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"one"}]},"uuid":"a1"}"#,
        #"{"parentUuid":"a1","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":900,"uuid":"t1"}"#,
        #"{"type":"permission-mode","permissionMode":"default","sessionId":"s1"}"#,
        #"{"parentUuid":null,"logicalParentUuid":"t1","isSidechain":false,"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"manual"},"uuid":"c1"}"#,
        #"{"parentUuid":"c1","isSidechain":false,"type":"user","isCompactSummary":true,"message":{"role":"user","content":"Summary"},"uuid":"cs1"}"#,
        #"{"parentUuid":"cs1","isSidechain":false,"type":"user","message":{"role":"user","content":"<command-name>/compact</command-name>"},"uuid":"k1"}"#,
        #"{"parentUuid":null,"logicalParentUuid":"missing","isSidechain":false,"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto"},"uuid":"c2"}"#,
        #"{"parentUuid":"c2","isSidechain":false,"type":"user","message":{"role":"user","content":"second"},"uuid":"u2"}"#,
        #"{"parentUuid":null,"logicalParentUuid":"u3","isSidechain":false,"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto"},"uuid":"c3"}"#,
        #"{"parentUuid":"c3","isSidechain":false,"type":"user","message":{"role":"user","content":"third"},"uuid":"u3"}"#,
    ]
}

/// First prompt of a session withdrawn with Esc, then the next prompt, from Claude Code 2.1.327 (trimmed): both prompts
/// have no `parentUuid`, so the withdrawn prompt `w1` and its attachment `w2` leave the chain.
private enum WithdrawnFirstPrompt {
    static let lines: [String] = [
        #"{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"Write a haiku about rivers"},"uuid":"w1"}"#,
        #"{"parentUuid":"w1","isSidechain":false,"type":"attachment","attachment":{"type":"prompt_snapshot"},"uuid":"w2"}"#,
        #"{"type":"last-prompt","leafUuid":"w2","sessionId":"s1"}"#,
        #"{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"Reply with just the word hi"},"uuid":"p1"}"#,
        #"{"parentUuid":"p1","isSidechain":false,"type":"attachment","attachment":{"type":"prompt_snapshot"},"uuid":"p2"}"#,
        #"{"parentUuid":"p2","isSidechain":false,"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"hi"}]},"uuid":"a1"}"#,
        #"{"parentUuid":"a1","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":700,"uuid":"t1"}"#,
    ]
}

private func lines(_ texts: [String]) -> [TranscriptLine] {
    texts.map { TranscriptParser.line(Data($0.utf8)) }
}

private func entry(_ id: String, _ text: String) -> TranscriptEntry {
    TranscriptEntry(id: id, content: .userPrompt(UserPrompt(text: text)))
}

@Suite struct TranscriptBranchTests {
    @Test func rewindHidesTheAbandonedBranch() {
        let transcript = Transcript(lines: lines(Rewind.beforeRewind + Rewind.afterRewind))
        #expect(transcript.entries.map(\.id) == Rewind.activeIDs)
        #expect(transcript.permissionMode == .plan)
    }

    @Test func rewindAppliedIncrementallyMatchesOneRead() {
        var transcript = Transcript(lines: lines(Rewind.beforeRewind))
        #expect(transcript.entries.map(\.id).contains("n18-0"))
        for line in lines(Rewind.afterRewind) { transcript.apply([line]) }
        #expect(transcript == Transcript(lines: lines(Rewind.beforeRewind + Rewind.afterRewind)))
        #expect(transcript.entries.map(\.id) == Rewind.activeIDs)
    }

    @Test func parallelToolResultsOffTheChainStay() throws {
        let transcript = Transcript(lines: lines(Rewind.beforeRewind + Rewind.afterRewind))
        let results = transcript.entries.compactMap { entry -> String? in
            guard case let .toolCall(call) = entry.content else { return nil }
            return call.result?.content
        }
        #expect(results == ["P1", "P2"])
    }

    @Test func compactionKeepsHistoryBeforeTheBoundary() {
        let transcript = Transcript(lines: lines(Compaction.lines))
        #expect(transcript.entries.map(\.id) == ["u1", "a1-0", "t1", "c1", "k1", "c2", "u2", "c3", "u3"])
        #expect(transcript.entries[3].content == .compactBoundary(summary: "Summary"))
    }

    @Test func nodeWithoutParentStartsANewChain() {
        let all = lines(WithdrawnFirstPrompt.lines)
        #expect(Transcript(lines: all).entries.map(\.id) == ["p1", "a1-0", "t1"])
        var transcript = Transcript(lines: Array(all.prefix(3)))
        #expect(transcript.entries.map(\.id) == ["w1"])
        for line in all.dropFirst(3) { transcript.apply([line]) }
        #expect(transcript == Transcript(lines: all))
    }

    @Test func rereadLinesChangeNothing() {
        let all = lines(Rewind.beforeRewind + Rewind.afterRewind)
        var transcript = Transcript(lines: all)
        let once = transcript
        transcript.apply(all)
        #expect(transcript.entries == once.entries)
        #expect(transcript.permissionMode == once.permissionMode)
    }

    @Test func realShapeTranscriptReadsAsLines() {
        let shape = [
            #"{"parentUuid":"u3","isSidechain":false,"type":"attachment","attachment":{"type":"queued_command","prompt":"also check tests","commandMode":"prompt"},"uuid":"q1"}"#,
            #"{"parentUuid":"q1","isSidechain":false,"type":"attachment","attachment":{"type":"hook_success"},"uuid":"h1"}"#,
            #"{"parentUuid":"q1","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"uuid":"u4"}"#,
            #"{"type":"ai-title","aiTitle":"Title","sessionId":"s1"}"#,
        ]
        let transcript = Transcript(lines: lines(shape))
        #expect(transcript.entries.map(\.id) == ["q1", "u4"])
        #expect(transcript.title == "Title")
    }

    @Test func parserAssignsNodes() {
        let parsed = lines(Rewind.beforeRewind)
        #expect(parsed[0].node == TranscriptNode(uuid: "n00", parent: nil))
        #expect(parsed[2].node == TranscriptNode(uuid: "n03", parent: "n02", kind: .assistant(messageID: "msg_eLXmzT")))
        #expect(parsed[10].node == TranscriptNode(uuid: "n11", parent: "n09", kind: .toolResult))
        #expect(parsed[15].node == nil)
        #expect(TranscriptParser.line(Data(Compaction.lines[4].utf8)).node?.parent == "t1")
        let sidechain = #"{"parentUuid":"x","isSidechain":true,"type":"user","message":{"role":"user","content":"hi"},"uuid":"s1"}"#
        #expect(TranscriptParser.line(Data(sidechain.utf8)).node == nil)
        #expect(TranscriptParser.line(Data(sidechain.utf8), includeSidechains: true).node?.uuid == "s1")
    }

    @Test func branchReportsNodesThatChangedState() {
        var branch = TranscriptBranch()
        _ = branch.append([
            TranscriptNode(uuid: "a", parent: nil), TranscriptNode(uuid: "b", parent: "a"),
            TranscriptNode(uuid: "c", parent: "b"),
        ])
        let rewind = branch.append([TranscriptNode(uuid: "d", parent: "a")])
        #expect(rewind.indices == [3])
        #expect(rewind.changed == [1, 2])
        #expect((0..<4).map(branch.isActive) == [true, false, false, true])
        let repeated = branch.append([TranscriptNode(uuid: "b", parent: "a")])
        #expect(repeated == TranscriptBranch.Update(indices: [1], changed: []))
    }

    @Test func rewindHidesEntriesUntilTheNextNode() {
        var transcript = Transcript(lines: [
            TranscriptLine(node: TranscriptNode(uuid: "u1", parent: nil), records: [.entry(entry("u1", "first"))]),
            TranscriptLine(node: TranscriptNode(uuid: "u2", parent: "u1"), records: [.entry(entry("u2", "second"))]),
        ])
        transcript.rewind(before: "u2")
        #expect(transcript.entries.map(\.id) == ["u1"])
        transcript.apply([TranscriptLine(records: [.title("Title")])])
        #expect(transcript.entries.map(\.id) == ["u1"])
        transcript.apply([TranscriptLine(node: TranscriptNode(uuid: "u3", parent: "u1"), records: [.entry(entry("u3", "third"))])])
        #expect(transcript.entries.map(\.id) == ["u1", "u3"])
        #expect(transcript.title == "Title")
    }
}
