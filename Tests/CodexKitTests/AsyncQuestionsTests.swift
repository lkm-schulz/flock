import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct AsyncQuestionsTests {
    private let session = AgentSessionID(kind: .codex, value: "t")
    private let questionItem =
        #"{"type":"agentMessage","id":"call_5","text":"Which env?\n- Staging\n- Prod\n\nFree text q?","phase":"final_answer","delivery":"async","questions":[{"title":"Which env?","options":["Staging","Prod"]},{"title":"Free text q?","options":null}],"memoryCitation":null,"moderation":null}"#

    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    private func item(_ text: String) throws -> WireItem { try json(text).decode(WireItem.self) }

    private func conversation(_ items: [String]) throws -> ThreadConversation {
        var conversation = ThreadConversation()
        for item in items {
            _ = conversation.handle(method: "item/completed", params: try json(#"{"threadId":"t","turnId":"u1","item":\#(item)}"#))
        }
        return conversation
    }

    private func reply(_ id: String, _ replies: [QuestionReply]) -> String {
        let text = AsyncQuestions.envelope(replies)
        let input = try! JSONValue(encoding: [["type": "text", "text": text]])
        let content = String(decoding: try! input.data(), as: UTF8.self)
        return #"{"type":"userMessage","id":"\#(id)","clientId":null,"content":\#(content)}"#
    }

    private func pending(_ conversation: ThreadConversation, excluded: Set<String> = []) -> [AgentRequest] {
        AsyncQuestions.pending(
            in: conversation.items, questions: conversation.asyncQuestions, excluded: excluded, session: session, now: Date()
        )
    }

    private var first: String { AsyncQuestions.questionID(item: "call_5", index: 0) }
    private var second: String { AsyncQuestions.questionID(item: "call_5", index: 1) }

    @Test func questionIDIsCompactJSON() {
        #expect(first == #"["request_user_input_async","call_5",0]"#)
    }

    /// The text the TUI sends (`docs/research/codex.md#async-questions`), byte for byte.
    @Test func envelopeMatchesTheTUI() {
        let text = AsyncQuestions.envelope([QuestionReply(questionID: first, question: "Which env?", answer: "Staging")])
        #expect(text == #"""
        <send_user_message_question_reply>
        [{"answer":"Staging","question":"Which env?","questionItemId":"[\"request_user_input_async\",\"call_5\",0]"}]
        </send_user_message_question_reply>
        """#)
    }

    @Test func envelopeQuestionIsOneLineOfAtMost512Bytes() throws {
        let long = String(repeating: "ä", count: 300) + "\nend"
        let text = AsyncQuestions.envelope([QuestionReply(questionID: first, question: "a\nb\r" + long, answer: "x")])
        let question = try #require(AsyncQuestions.replies(in: text)?.first?.question)
        #expect(question.hasPrefix("a b "))
        #expect(!question.contains("\n"))
        #expect(question.utf8.count <= 512)
        #expect(question.utf8.count >= 511)
    }

    @Test func repliesReadArraysSingleObjectsAndTheIDEPrefix() {
        let replies = [
            QuestionReply(questionID: first, question: "Which env?", answer: "Prod"),
            QuestionReply(questionID: second, question: "Free text q?", answer: "say \"hi\"\nthere"),
        ]
        #expect(AsyncQuestions.replies(in: AsyncQuestions.envelope(replies)) == replies)
        let single = #"<send_user_message_question_reply>{"answer":"Prod","question":"Which env?","questionItemId":"x"}</send_user_message_question_reply>"#
        #expect(AsyncQuestions.replies(in: single) == [QuestionReply(questionID: "x", question: "Which env?", answer: "Prod")])
        let ide = "# Context from my IDE setup:\nfile a\n## My request for Codex:\n" + AsyncQuestions.envelope(replies)
        #expect(AsyncQuestions.replies(in: ide) == replies)
    }

    @Test func otherTextIsNoReply() {
        #expect(AsyncQuestions.replies(in: "hello") == nil)
        #expect(AsyncQuestions.replies(in: "<send_user_message_question_reply>[]</send_user_message_question_reply>") == nil)
        #expect(AsyncQuestions.replies(in: "<send_user_message_question_reply>[{\"answer\":1}]</send_user_message_question_reply>") == nil)
        #expect(AsyncQuestions.replies(in: "before " + AsyncQuestions.envelope([QuestionReply(questionID: "x", question: "q", answer: "a")])) == nil)
    }

    @Test func asyncAgentMessageDecodesItsQuestions() throws {
        guard case let .agentMessage(text, _, questions) = try item(questionItem).body else { Issue.record("not a message"); return }
        #expect(text.hasPrefix("Which env?"))
        #expect(questions == [WireAsyncQuestion(title: "Which env?", options: ["Staging", "Prod"]), WireAsyncQuestion(title: "Free text q?")])
        let plain = try item(#"{"type":"agentMessage","id":"m","text":"hi","questions":[{"title":"x"}]}"#)
        #expect(plain.body == .agentMessage(text: "hi", phase: nil, questions: nil), "questions count only with delivery async")
    }

    @Test func replyMessageMapsToQuestionReplies() throws {
        let reply = QuestionReply(questionID: first, question: "Which env?", answer: "Staging")
        let content = ItemMapper.content(try item(self.reply("r1", [reply])))
        guard case let .userPrompt(prompt) = content else { Issue.record("not a prompt"); return }
        #expect(prompt.questionReplies == [reply])
        #expect(prompt.parts.isEmpty)
    }

    @Test func questionMessageIsPendingUntilEveryQuestionIsAnswered() throws {
        var conversation = try conversation([questionItem])
        let request = try #require(pending(conversation).first)
        #expect(request.id == "codex-async:call_5")
        #expect(request.itemID == "call_5")
        #expect(request.showsItem)
        #expect(!request.blocksTurn)
        guard case let .questions(questions) = request.kind else { Issue.record("not questions"); return }
        #expect(questions.map(\.id) == [first, second])
        #expect(questions[0].options.map(\.label) == ["Staging", "Prod"])
        #expect(questions.allSatisfy { $0.allowsOther })

        _ = conversation.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u1","item":\#(reply("r1", [QuestionReply(questionID: first, question: "Which env?", answer: "Prod")]))}"#
        ))
        guard case let .questions(remaining)? = pending(conversation).first?.kind else { Issue.record("no request left"); return }
        #expect(remaining.map(\.id) == [second])

        _ = conversation.handle(method: "item/completed", params: try json(
            #"{"threadId":"t","turnId":"u1","item":\#(reply("r2", [QuestionReply(questionID: second, question: "Free text q?", answer: "x")]))}"#
        ))
        #expect(pending(conversation).isEmpty)
    }

    @Test func anotherPromptEndsEarlierQuestions() throws {
        let conversation = try conversation([
            questionItem,
            #"{"type":"userMessage","id":"p1","clientId":null,"content":[{"type":"text","text":"never mind"}]}"#,
        ])
        #expect(pending(conversation).isEmpty)
    }

    @Test func excludedQuestionsAreLeftOut() throws {
        let conversation = try conversation([questionItem])
        guard case let .questions(questions)? = pending(conversation, excluded: [first]).first?.kind else {
            Issue.record("no request"); return
        }
        #expect(questions.map(\.id) == [second])
        #expect(pending(conversation, excluded: [first, second]).isEmpty)
    }

    @Test func historyPagesCarryTheQuestions() throws {
        var conversation = ThreadConversation()
        let turn = try json(#"{"id":"u1","status":"completed","items":[\#(questionItem)]}"#).decode(WireTurn.self)
        _ = conversation.loadHistory([turn], isComplete: true)
        #expect(pending(conversation).count == 1)
    }
}
