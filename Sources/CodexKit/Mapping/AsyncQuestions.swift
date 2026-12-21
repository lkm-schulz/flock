import AgentKit
import Foundation
import HerdrKit

/// Codex async questions (`request_user_input_async`) as `AgentRequest`s, and their reply envelope. Pure.
///
/// Contract:
/// - A question is an entry of an `agentMessage` with `delivery` `async` and `questions`; its id is the compact JSON
///   `["request_user_input_async","<item id>",<index>]`, as Codex and the TUI name it.
/// - `pending` walks the items in conversation order: a question message adds its questions; a user prompt with
///   `questionReplies` removes the questions it names; any other user prompt removes every question before it (the
///   user moved on). Questions in `excluded` (dismissed or answered in this app) are left out. One request per message,
///   with its remaining questions, oldest first; the request hides the message (`showsItem`), which the card shows.
/// - `envelope` builds the text the TUI sends for answers: `<send_user_message_question_reply>`, a newline, a compact
///   JSON array of `{answer, question, questionItemId}` (keys sorted, no escaped slashes), a newline, the end tag. The
///   question is cut to 512 bytes on a character boundary, then line breaks become spaces.
/// - `replies(in:)` reads such an envelope (also a single object, and after the IDE context prefix the TUI accepts);
///   nil for any other text or an empty array.
enum AsyncQuestions {
    static let toolName = "request_user_input_async"
    static let startTag = "<send_user_message_question_reply>"
    static let endTag = "</send_user_message_question_reply>"
    private static let idePrefix = "# Context from my IDE setup:\n"
    private static let ideRequest = "\n## My request for Codex:\n"

    static func questionID(item: String, index: Int) -> String {
        "[\(json(.string(toolName))),\(json(.string(item))),\(index)]"
    }

    static func requestID(item: String) -> String { "codex-async:\(item)" }

    static func pending(
        in items: [ConversationItem], questions: [String: [WireAsyncQuestion]], excluded: Set<String>,
        session: AgentSessionID, now: Date
    ) -> [AgentRequest] {
        var open: [(item: ConversationItem, questions: [Question])] = []
        for item in items {
            if let asked = questions[item.id] {
                let entries = asked.enumerated().map { index, question in
                    Question(
                        id: questionID(item: item.id, index: index), question: question.title,
                        options: (question.options ?? []).map { Question.Option(label: $0) }, allowsOther: true
                    )
                }
                open.append((item, entries))
            } else if case let .userPrompt(prompt) = item.content {
                if prompt.questionReplies.isEmpty {
                    open.removeAll()
                } else {
                    let answered = Set(prompt.questionReplies.map(\.questionID))
                    for index in open.indices { open[index].questions.removeAll { answered.contains($0.id) } }
                }
            }
        }
        return open.compactMap { item, questions in
            let remaining = questions.filter { !excluded.contains($0.id) }
            guard !remaining.isEmpty else { return nil }
            return AgentRequest(
                id: requestID(item: item.id), session: session, created: item.timestamp ?? now, kind: .questions(remaining),
                itemID: item.id, showsItem: true, blocksTurn: false
            )
        }
    }

    static func envelope(_ replies: [QuestionReply]) -> String {
        let entries = replies.map { reply -> JSONValue in
            var question = String.UnicodeScalarView()
            var bytes = 0
            for scalar in reply.question.unicodeScalars {
                bytes += UTF8.width(scalar)
                if bytes > 512 { break }
                question.append(scalar)
            }
            let line = String(question).replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            return ["answer": .string(reply.answer), "question": .string(line), "questionItemId": .string(reply.questionID)]
        }
        return "\(startTag)\n\(json(.array(entries)))\n\(endTag)"
    }

    static func replies(in text: String) -> [QuestionReply]? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(idePrefix) {
            guard let range = text.range(of: ideRequest, options: .backwards) else { return nil }
            text = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix(startTag), text.hasSuffix(endTag), text.count >= startTag.count + endTag.count else { return nil }
        let body = text.dropFirst(startTag.count).dropLast(endTag.count)
        guard let value = try? JSONValue.parse(Data(body.utf8)) else { return nil }
        let entries = value.arrayValue ?? [value]
        var replies: [QuestionReply] = []
        for entry in entries {
            guard let id = entry["questionItemId"]?.stringValue, let question = entry["question"]?.stringValue,
                  let answer = entry["answer"]?.stringValue else { return nil }
            replies.append(QuestionReply(questionID: id, question: question, answer: answer))
        }
        return replies.isEmpty ? nil : replies
    }

    private static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
