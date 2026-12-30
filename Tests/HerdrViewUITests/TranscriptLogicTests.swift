import AgentKit
import ClaudeKit
import HerdrKit
@testable import HerdrViewUI
import Testing

@Test func rewindPathsRespectProjectBoundaries() {
    let path = "/work/app/Sources/Main.swift"
    #expect(RewindFiles.displayPath(path, in: "/work/app") == "Sources/Main.swift")
    #expect(RewindFiles.displayPath(path, in: "/work/app/") == "Sources/Main.swift")
    #expect(RewindFiles.displayPath(path, in: "/work/ap") == path)
    #expect(RewindFiles.displayPath(path, in: nil) == path)
    let outside = "/work/app/../other/Main.swift"
    #expect(RewindFiles.displayPath(outside, in: "/work/app") == outside)
}

struct LineDiffTests {
    @Test func changedLineBetweenContext() {
        let lines = LineDiff.lines(old: "a\nb\nc", new: "a\nB\nc")
        #expect(lines == [
            DiffLine(kind: .context, text: "a"),
            DiffLine(kind: .deleted, text: "b"),
            DiffLine(kind: .inserted, text: "B"),
            DiffLine(kind: .context, text: "c"),
        ])
    }

    @Test func insertionOnly() {
        let lines = LineDiff.lines(old: "a\nc", new: "a\nb\nc")
        #expect(lines.map(\.kind) == [.context, .inserted, .context])
    }

    @Test func newFileIsAllInserted() {
        #expect(LineDiff.lines(old: "", new: "x\ny").map(\.kind) == [.inserted, .inserted])
    }

    @Test func unifiedDiffKeepsHunkLinesAndDropsHeaders() {
        let diff = """
            diff --git a/q.sql b/q.sql
            index 1..2 100644
            --- a/q.sql
            +++ b/q.sql
            @@ -1,3 +1,3 @@
             select 1;
            --- old comment
            +++ new comment
             select 2;
            \\ No newline at end of file
            """
        #expect(LineDiff.lines(unifiedDiff: diff) == [
            DiffLine(kind: .context, text: "select 1;"),
            DiffLine(kind: .deleted, text: "-- old comment"),
            DiffLine(kind: .inserted, text: "++ new comment"),
            DiffLine(kind: .context, text: "select 2;"),
        ])
    }
}

struct ToolPresentationTests {
    @Test func editDiffAndStat() {
        let call = ToolCall(id: "1", name: "Edit", input: [
            "file_path": "/a.swift", "old_string": "a\nb", "new_string": "a\nc\nd",
        ])
        guard case let .diff(path, edits) = ToolPresentation.detail(of: ClaudeConversation.tool(call)) else {
            Issue.record("diff expected")
            return
        }
        #expect(path == "/a.swift")
        #expect(edits.count == 1)
        let stat = ToolPresentation.diffStat(of: ClaudeConversation.tool(call))
        #expect(stat?.added == 2)
        #expect(stat?.removed == 1)
    }

    @Test func multiEditHasOneDiffPerEdit() {
        let call = ToolCall(id: "1", name: "MultiEdit", input: [
            "file_path": "/a", "edits": [["old_string": "x", "new_string": "y"], ["old_string": "p", "new_string": "q"]],
        ])
        guard case let .diff(_, edits) = ToolPresentation.detail(of: ClaudeConversation.tool(call)) else {
            Issue.record("diff expected")
            return
        }
        #expect(edits.count == 2)
    }

    /// A trailing newline ends the last line of a written file; it does not start another one.
    @Test func writtenFileCountsLines() {
        let oneLine = ToolCall(id: "1", name: "Write", input: ["file_path": "/a", "content": "hello\n"])
        #expect(ToolPresentation.diffStat(of: ClaudeConversation.tool(oneLine))! == (1, 0))
        let unterminated = ToolCall(id: "2", name: "Write", input: ["file_path": "/a", "content": "a\nb"])
        #expect(ToolPresentation.diffStat(of: ClaudeConversation.tool(unterminated))! == (2, 0))
        let blankLast = ToolCall(id: "3", name: "Write", input: ["file_path": "/a", "content": "a\n\n"])
        #expect(ToolPresentation.diffStat(of: ClaudeConversation.tool(blankLast))! == (2, 0))
        let empty = ToolCall(id: "4", name: "Write", input: ["file_path": "/a", "content": ""])
        #expect(ToolPresentation.diffStat(of: ClaudeConversation.tool(empty))! == (0, 0))
    }

    /// Codex reports the content of an added or deleted file, not a unified diff (`item_builders.rs`).
    @Test func codexAddedAndDeletedFilesCountTheirLines() {
        func stat(_ change: FileChange) -> (added: Int, removed: Int)? {
            ToolPresentation.diffStat(of: ToolUse(id: "f", name: "fileChange", kind: .edit([change]), summary: "", status: .completed))
        }
        #expect(stat(FileChange(path: "/w/a.txt", operation: .add, patch: .write("hello\n")))! == (1, 0))
        #expect(stat(FileChange(path: "/w/a.txt", operation: .delete, patch: .write("a\nb\n")))! == (0, 2))
        let update = "@@ -1 +1,2 @@\n a\n+b\n"
        #expect(stat(FileChange(path: "/w/a.txt", patch: .unifiedDiff(update)))! == (1, 0))
    }

    @Test func bashShowsCommand() {
        let call = ToolCall(id: "1", name: "Bash", input: ["command": "swift build"])
        #expect(ToolPresentation.detail(of: ClaudeConversation.tool(call)) == .command("swift build"))
        #expect(ToolPresentation.diffStat(of: ClaudeConversation.tool(call)) == nil)
    }

    @Test func otherToolsShowInputOrNothing() {
        #expect(ToolPresentation.detail(of: ClaudeConversation.tool(ToolCall(id: "1", name: "Glob"))) == .none)
        guard case let .input(json) = ToolPresentation.detail(of: ClaudeConversation.tool(ToolCall(id: "1", name: "Glob", input: ["pattern": "*.swift"]))) else {
            Issue.record("input expected")
            return
        }
        #expect(json.contains("*.swift"))
    }
}

struct QuestionAnswersTests {
    private let single = Question(
        id: "Which?", question: "Which?", options: [.init(label: "A"), .init(label: "B")]
    )
    private let multi = Question(
        id: "Checks?", question: "Checks?", options: [.init(label: "X"), .init(label: "Y"), .init(label: "Z")], multiSelect: true
    )

    @Test func escapeDismissesOnlyWhenAllowedAndNotEditing() {
        var state = QuestionEditing()
        #expect(state.handle(.escape, in: single) == .dismiss)
        #expect(state.handle(.down, in: single) == .handled)
        #expect(state.handle(.escape, in: single) == .dismiss)
        #expect(state.handle(.escape, in: single, requiresExplicitAnswer: true) == .handled)
        state.type("Custom", in: single)
        #expect(state.handle(.escape, in: single) == .handled)
        #expect(state.handle(.escape, in: single) == .dismiss)
    }

    @Test func escapeRestoresClearedOptionBeforeDismissal() {
        var state = QuestionEditing()
        state.choose(0, in: multi)
        state.edit(0, in: multi)
        state.type("", in: multi)
        #expect(state.handle(.escape, in: multi) == .handled)
        #expect(state.answers.answers(for: [multi]) == ["Checks?": ["X"]])
        #expect(state.handle(.escape, in: multi) == .dismiss)
    }

    @Test func returnRequiresNavigationAndArrowsWrap() {
        var state = QuestionEditing()
        #expect(state.handle(.submit, in: single) == .handled)
        #expect(state.answers.answers(for: [single]) == nil)
        #expect(state.handle(.up, in: single) == .handled)
        #expect(state.highlight == 1)
        #expect(state.handle(.down, in: single) == .handled)
        #expect(state.handle(.submit, in: single) == .advance)
        #expect(state.answers.answers(for: [single]) == ["Which?": ["A"]])
    }

    @Test func editSendsCustomAnswerAndLeavesCursorKeysToTextView() {
        var state = QuestionEditing()
        #expect(state.handle(.down, in: single) == .handled)
        #expect(state.handle(.tab, in: single) == .handled)
        #expect(state.text(single) == "A")
        #expect(state.handle(.up, in: single) == .passOn)
        #expect(state.handle(.space, in: single) == .passOn)
        state.type("A with changes", in: single)
        #expect(state.handle(.submit, in: single) == .advance)
        #expect(state.answers.answers(for: [single]) == ["Which?": ["A with changes"]])
    }

    @Test func cancelRestoresSelectionAndConfirmationKeepsOtherPages() {
        var state = QuestionEditing()
        state.choose(1, in: single)
        state.show(1)
        #expect(state.highlight == nil)
        #expect(state.handle(.down, in: multi) == .handled)
        #expect(state.handle(.space, in: multi) == .handled)
        #expect(state.handle(.tab, in: multi) == .handled)
        state.type("Edited X", in: multi)
        #expect(state.answers.answers(for: [multi]) == ["Checks?": ["Edited X"]])
        #expect(state.handle(.escape, in: multi) == .handled)
        #expect(state.text(multi).isEmpty)
        #expect(state.handle(.confirm, in: multi) == .advance)
        #expect(state.answers.answers(for: [single, multi]) == ["Which?": ["B"], "Checks?": ["X"]])
    }

    @Test func partialReplyRetainsOnlyUnchangedQuestions() {
        var state = QuestionEditing()
        state.choose(0, in: single)
        state.show(1)
        state.type("Custom", in: multi)
        let draft = QuestionDraft(id: "group", questions: [single, multi], state: state)
        #expect(draft.editing(for: "group", questions: [single, multi]).page == 1)
        let remaining = draft.editing(for: "group", questions: [multi])
        #expect(remaining.page == 0)
        #expect(remaining.text(multi) == "Custom")
        #expect(remaining.answers.answers(for: [single]) == nil)
        #expect(draft.editing(for: "new", questions: [multi]).text(multi).isEmpty)
        var changed = multi
        changed.options = []
        #expect(draft.editing(for: "group", questions: [changed]).text(changed).isEmpty)
    }

    @Test func togglingDuringEditPreservesIndependentChanges() {
        var state = QuestionEditing()
        state.choose(0, in: multi)
        state.edit(0, in: multi)
        state.choose(1, in: multi)
        #expect(state.handle(.escape, in: multi) == .handled)
        #expect(state.answers.answers(for: [multi]) == ["Checks?": ["X", "Y"]])
        state.edit(0, in: multi)
        state.choose(0, in: multi)
        #expect(state.answers.answers(for: [multi]) == ["Checks?": ["X", "Y"]])
        state.type(" Y ", in: multi)
        #expect(state.answers.answers(for: [multi]) == ["Checks?": ["X", "Y"]])
    }

    @Test func restrictedOptionsCannotBeEditedWithTab() {
        var restricted = single
        restricted.allowsOther = false
        var state = QuestionEditing()
        #expect(state.handle(.up, in: restricted) == .handled)
        #expect(state.handle(.tab, in: restricted) == .passOn)
        #expect(state.text(restricted).isEmpty)
    }

    @Test func formAnswersPreserveWhitespaceAndEmptyValues() {
        let text = Question(id: "text", question: "Text", formRequired: true)
        let separator = Question(id: "sep", question: "Delimiter", formRequired: false)
        var tags = multi
        tags.formRequired = true
        var answers = QuestionAnswers()
        #expect(answers.answers(for: [text, separator, tags]) == ["text": [""], "Checks?": []])
        answers.setOther(" a ", in: text)
        answers.setOther(" ", in: separator)
        #expect(answers.answers(for: [text, separator]) == ["text": [" a "], "sep": [" "]])
    }

    @Test func optionalFormFieldsCanBeOmittedOrCleared() {
        var optional = single
        optional.formRequired = false
        var answers = QuestionAnswers()
        #expect(answers.answers(for: [optional, multi]) == nil)
        #expect(answers.answers(for: [optional]) == [:])
        answers.toggle("A", in: optional)
        #expect(answers.answers(for: [optional]) == ["Which?": ["A"]])
        answers.toggle("A", in: optional)
        #expect(answers.answers(for: [optional]) == [:])
    }

    @Test func incompleteUntilEveryQuestionAnswered() {
        var answers = QuestionAnswers()
        answers.toggle("A", in: single)
        #expect(answers.answers(for: [single, multi]) == nil)
        answers.toggle("Y", in: multi)
        #expect(answers.answers(for: [single, multi]) == ["Which?": ["A"], "Checks?": ["Y"]])
    }

    @Test func singleSelectReplacesChoice() {
        var answers = QuestionAnswers()
        answers.toggle("A", in: single)
        answers.toggle("B", in: single)
        #expect(answers.answers(for: [single]) == ["Which?": ["B"]])
    }

    @Test func multiSelectTogglesInOptionOrderWithOtherLast() {
        var answers = QuestionAnswers()
        answers.toggle("Z", in: multi)
        answers.toggle("X", in: multi)
        answers.toggle("Y", in: multi)
        answers.toggle("Y", in: multi)
        answers.setOther("Lint", in: multi)
        #expect(answers.answers(for: [multi]) == ["Checks?": ["X", "Z", "Lint"]])
    }

    @Test func singleSelectOtherReplacesOption() {
        var answers = QuestionAnswers()
        answers.toggle("A", in: single)
        answers.setOther("Neither", in: single)
        #expect(!answers.isSelected("A", in: single))
        #expect(answers.answers(for: [single]) == ["Which?": ["Neither"]])
    }
}

@Suite struct SubagentMessagesTests {
    private func prompt(_ text: String) -> TranscriptEntry {
        TranscriptEntry(id: text, timestamp: nil, content: .userPrompt(UserPrompt(text: text)))
    }

    @Test func messageStaysPendingUntilTheTranscriptRecordsIt() {
        let entries = [prompt("Look around"), prompt("/tmp/a.png check this"), prompt("again")]
        let sent = ["check this", "again", "again", "new"].map { SubagentMessages.Send(text: $0) }
        let items = ClaudeConversation.items(entries)
        let messages = SubagentMessages(sent, in: items)
        #expect(messages.pending.map(\.id) == [sent[2].id, sent[3].id])
        #expect(messages.confirmed == [items[1].id: sent[0].sentAt, items[2].id: sent[1].sentAt])
        #expect(SubagentMessages(sent, in: []).pending.map(\.id) == sent.map(\.id))
    }
}

@Suite struct EmptyChatGreetingTests {
    @Test func phraseIsStablePerSeedAndVariesAcrossSeeds() {
        let seeds = (0..<200).map { "session-\($0)" }
        let picks = seeds.map(EmptyChatGreeting.phrase(seed:))
        #expect(picks == seeds.map(EmptyChatGreeting.phrase(seed:)))
        #expect(Set(picks).count > EmptyChatGreeting.phrases.count / 2)
        // FNV-1a of the empty string is the offset basis, so the pick is fixed across launches.
        #expect(EmptyChatGreeting.phrase(seed: "") == EmptyChatGreeting.phrases[Int(0xcbf2_9ce4_8422_2325 % UInt64(EmptyChatGreeting.phrases.count))])
    }
}

struct SubagentToolLineTests {
    @Test func knownKindsReadLikeTheBatchLines() {
        let command = SubagentProgress.Tool(
            name: "commandExecution", summary: "swift test", kind: .command(CommandRun(command: "swift test")), isRunning: true
        )
        #expect(ToolPresentation.activity(command) == "Running swift test")
        let edit = SubagentProgress.Tool(name: "fileChange", summary: "/a/Model.swift", kind: .edit([FileChange(path: "/a/Model.swift", patch: .write(""))]))
        #expect(ToolPresentation.activity(edit) == "Edited Model.swift")
        let search = SubagentProgress.Tool(name: "commandExecution", summary: "rg retry", kind: .search(query: "retry", path: nil))
        #expect(ToolPresentation.activity(search) == "Explored rg retry")
    }

    @Test func otherKindsAndClaudeToolsKeepTheirName() {
        #expect(ToolPresentation.activity(SubagentProgress.Tool(name: "Bash", summary: "swift test")) == "Bash swift test")
        #expect(ToolPresentation.activity(SubagentProgress.Tool(name: "sleep", summary: "2 s", kind: .other)) == "sleep 2 s")
    }
}
