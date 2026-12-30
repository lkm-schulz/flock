import AgentKit
import ClaudeKit
import Foundation
import HerdrKit

struct ClaudePermission: Sendable {
    let id: String
    let tool: String
    var hook: HookRequest
    private var input: [String: JSONValue]
    private var questions: ArraySlice<JSONValue>
    private var answers: [String: JSONValue] = [:]

    init?(id: String, request: JSONValue, session: String = "") {
        guard request["subtype"]?.stringValue == "can_use_tool",
              let name = request["tool_name"]?.stringValue,
              let fields = request["input"]?.objectValue else { return nil }
        let kind: HookRequest.Kind
        let input = JSONValue.object(fields)
        switch name {
        case "AskUserQuestion":
            let prompts = (fields["questions"]?.arrayValue ?? []).map { item in
                HookRequest.Question(
                    question: item["question"]?.stringValue ?? "", header: item["header"]?.stringValue ?? "",
                    options: (item["options"]?.arrayValue ?? []).compactMap { option in
                        guard let label = option["label"]?.stringValue else { return nil }
                        return .init(label: label, description: option["description"]?.stringValue)
                    }, multiSelect: item["multiSelect"]?.boolValue == true
                )
            }
            guard !prompts.isEmpty, !prompts.contains(where: { $0.question.isEmpty }),
                  Set(prompts.map(\.question)).count == prompts.count else { return nil }
            kind = .question(prompts, input: input)
        case "ExitPlanMode":
            kind = .plan(fields["plan"]?.stringValue ?? "", input: input)
        default: kind = .permission(tool: name, summary: TranscriptParser.toolSummary(input), input: input)
        }
        hook = HookRequest(id: UUID().uuidString, sessionID: .init(rawValue: session), created: Date(), kind: kind,
                           toolUseID: request["tool_use_id"]?.stringValue,
                           permissionSuggestions: request["permission_suggestions"]?.arrayValue ?? [])
        self.id = id
        tool = name
        self.input = fields
        questions = name == "AskUserQuestion" ? (fields["questions"]?.arrayValue ?? [])[...] : []
    }

    var card: AgentRequest {
        ClaudeRequests.request(hook)
    }

    func reply(_ response: RequestResponse) throws -> JSONValue {
        switch (response, card.kind) {
        case let (.choose(value), .plan(_, options)) where !options.contains(where: { $0.id == value }):
            throw AgentError.invalidResponse("Choose an offered plan option.")
        case let (.answer(values), .questions(items)):
            guard values.count == items.count, items.allSatisfy({ item in
                guard let answers = values[item.id], !answers.isEmpty, item.multiSelect || answers.count == 1 else { return false }
                return answers.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }) else { throw AgentError.invalidResponse("Answer each question.") }
        default: break
        }
        let decision = try ClaudeRequests.decision(for: response, to: hook)
        guard let body = try decision.hookOutput(for: hook.kind)["hookSpecificOutput"]?["decision"] else {
            throw AgentError.unsupported("Terminal handoff")
        }
        return ClaudeControlRequest.response(id: id, body: body)
    }

    private var options: [JSONValue] { questions.first?["options"]?.arrayValue ?? [] }

    var prompt: String {
        guard let question = questions.first?["question"]?.stringValue else {
            let details = (try? JSONValue.object(input).data()).map { String(decoding: $0, as: UTF8.self) }
            return "Allow \(tool)?\n\(details ?? "")"
        }
        var lines = [question]
        for option in options {
            guard let label = option["label"]?.stringValue else { continue }
            let description = option["description"]?.stringValue
            lines.append(description.map { label + " · " + $0 } ?? label)
        }
        if questions.first?["multiSelect"]?.boolValue == true {
            lines.append("Separate multiple answers with commas.")
        }
        return lines.joined(separator: "\n")
    }

    var choices: [String] {
        if questions.isEmpty { return ["Allow", "Deny"] }
        if questions.first?["multiSelect"]?.boolValue == true { return [] }
        return options.compactMap { $0["label"]?.stringValue }
    }

    mutating func answer(_ choice: String) throws -> JSONValue? {
        let result: JSONValue
        if let question = questions.first?["question"]?.stringValue {
            guard !choice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RuntimeError("Enter an answer.")
            }
            answers[question] = .string(choice)
            questions.removeFirst()
            guard questions.isEmpty else { return nil }
            input["answers"] = .object(answers)
            result = ["behavior": "allow", "updatedInput": .object(input)]
        } else {
            switch choice {
            case "Allow": result = ["behavior": "allow", "updatedInput": .object(input)]
            case "Deny": result = ["behavior": "deny", "message": "The user denied this request."]
            default: throw RuntimeError("Choose Allow or Deny.")
            }
        }
        return ClaudeControlRequest.response(id: id, body: result)
    }
}

struct ClaudeStream {
    private(set) var hasReply = false
    private(set) var hasAPIError = false
    private var reportedOutput = false
    private var started = false
    private var streamed: [String] = []

    mutating func consume(_ object: JSONValue, emit: (AgentEvent) -> Void) {
        guard object["parent_tool_use_id"]?.stringValue == nil else { return }
        switch object["type"]?.stringValue {
        case "stream_event":
            guard let event = object["event"] else { return }
            // Thinking and tool input reach the transcript only with the completed assistant block.
            if !reportedOutput, let type = event["type"]?.stringValue,
               type == "content_block_delta" || (type == "content_block_start" && event["content_block"]?["type"] != "text") {
                reportedOutput = true
                emit(.outputStarted)
            }
            switch event["type"]?.stringValue {
            case "message_start":
                streamed.removeAll()
                started = false
            case "content_block_start":
                started = false
                if let text = event["content_block"]?["text"]?.stringValue { append(text, emit: emit) }
            case "content_block_delta":
                if let text = event["delta"]?["text"]?.stringValue { append(text, emit: emit) }
            default: break
            }
        case "assistant":
            if TranscriptParser.isAPIError(object) {
                hasAPIError = true
                return
            }
            for block in object["message"]?["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    guard let text = block["text"]?.stringValue, !text.isEmpty else { continue }
                    // The CLI repeats streamed text in the final assistant block.
                    if streamed.first == text {
                        streamed.removeFirst()
                    } else {
                        emit(.message(role: "assistant", text: text))
                    }
                    hasReply = true
                case "tool_use":
                    if let name = block["name"]?.stringValue { emit(.message(role: "tool", text: name)) }
                default: break
                }
            }
        default: break
        }
    }

    private mutating func append(_ text: String, emit: (AgentEvent) -> Void) {
        guard !text.isEmpty else { return }
        hasReply = true
        if started, !streamed.isEmpty {
            streamed[streamed.count - 1].append(text)
            emit(.delta(text))
        } else {
            streamed.append(text)
            started = true
            emit(.message(role: "assistant", text: text))
        }
    }
}
