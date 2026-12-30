import AgentKit
import Foundation

/// Each displayed question gets a fresh ID because Codex can reuse RPC IDs on reconnect.
struct CodexRequest: Sendable {
    let request: AgentRequest
    private(set) var id = UUID().uuidString
    private var answers: [String: [String]] = [:]

    init(_ request: AgentRequest) {
        self.request = request
    }

    var displayed: AgentRequest {
        var card = request
        card.requiresExplicitAnswer = request.blocksTurn && request.formCancellationID == nil
        if case let .questions(questions) = card.kind {
            card.kind = .questions(questions.map { question in
                guard question.isSecret else { return question }
                return Question(id: question.id, question: "Codex requested a secret. Skip or answer in the Codex app.",
                                options: [.init(label: "Skip")], allowsOther: false)
            })
        }
        return card
    }

    func validated(_ response: RequestResponse) throws -> RequestResponse {
        switch (request.kind, response) {
        case let (.approval(approval), .choose(option)) where approval.options.contains(where: { $0.id == option }):
            return response
        case let (.plan(_, options), .choose(option)) where options.contains(where: { $0.id == option }):
            return response
        case (.questions, .deny) where !request.blocksTurn || request.formCancellationID != nil:
            return response
        case let (.questions, .choose(option)) where option == request.formCancellationID:
            return response
        case let (.questions(questions), .answer(answers)):
            guard Set(answers.keys).isSubset(of: Set(questions.map(\.id))) else { throw AgentError.invalidResponse("Unknown question.") }
            var result = answers
            for question in questions {
                if question.formRequired == false, answers[question.id] == nil { continue }
                guard let values = answers[question.id], !values.isEmpty || question.formRequired == true,
                      question.multiSelect || values.count == 1 else {
                    throw AgentError.invalidResponse("Choose an answer for each question.")
                }
                if question.isSecret {
                    guard values == ["Skip"] else { throw AgentError.invalidResponse("Secret answers are unavailable in Flock.") }
                    result[question.id] = []
                } else if !question.allowsOther && !question.options.isEmpty {
                    let options = Set(question.options.map(\.label))
                    guard values.allSatisfy(options.contains) else { throw AgentError.invalidResponse("Unknown answer.") }
                }
            }
            return .answer(result)
        default: throw AgentError.invalidResponse("Choose an offered option.")
        }
    }

    // The legacy command accepts a single string per question. Only structured cards can submit a list.
    private var needsStructuredAnswer: Bool {
        guard case let .questions(questions) = request.kind else { return false }
        return questions.contains { $0.multiSelect && $0.formRequired != nil }
    }

    var event: AgentEvent {
        if needsStructuredAnswer {
            return .request(id: id, prompt: "Answer the multiple-choice form in Flock.", choices: [], allowsText: false)
        }
        var allowsText = false
        let prompt: String
        let choices: [String]
        switch request.kind {
        case let .approval(approval):
            let subject: String
            switch approval.subject {
            case let .command(command):
                subject = [command.cwd, command.command].compactMap { $0 }.joined(separator: "\n")
            case let .fileChange(files):
                let paths = files.map(\.path).joined(separator: "\n")
                subject = paths.isEmpty ? "Allow Codex to change files?" : "Allow file changes?\n\(paths)"
            case let .tool(name, _, summary, input):
                let details = (try? input.data()).map { String(decoding: $0, as: UTF8.self) } ?? ""
                subject = [name, summary, approval.destination?.absoluteString, details].compactMap { $0 }.joined(separator: "\n")
            }
            prompt = [subject, approval.reason].compactMap { $0 }.joined(separator: "\n")
            choices = approval.options.map(\.label)
        case let .questions(questions):
            let question = questions[answers.count]
            if question.isSecret {
                prompt = "Codex requested a secret. Skip this question or answer in the Codex app."
                choices = ["Skip"]
            } else {
                allowsText = question.allowsOther
                let options = question.options.map { option in
                    option.description.map { "\(option.label): \($0)" } ?? option.label
                }
                prompt = ([question.question] + options).joined(separator: "\n")
                choices = question.options.map(\.label)
            }
        case let .plan(markdown, options):
            prompt = markdown
            choices = options.map(\.label)
        }
        return .request(id: id, prompt: prompt, choices: choices, allowsText: allowsText)
    }

    mutating func answer(_ choice: String) throws -> RequestResponse? {
        guard !needsStructuredAnswer else { throw RuntimeError("Answer the multiple-choice form in Flock.") }
        switch request.kind {
        case let .approval(approval):
            return try select(choice, from: approval.options)
        case let .plan(_, options):
            return try select(choice, from: options)
        case let .questions(questions):
            guard questions.indices.contains(answers.count) else { throw AgentError.requestGone(id: id) }
            let question = questions[answers.count]
            if question.isSecret {
                guard choice == "Skip" else { throw RuntimeError("Secret answers are unavailable in Flock.") }
                answers[question.id] = []
            } else {
                guard question.options.isEmpty || question.allowsOther || question.options.contains(where: { $0.label == choice }) else {
                    throw RuntimeError("Choose an available Codex answer.")
                }
                answers[question.id] = [choice]
            }
            guard answers.count < questions.count else { return .answer(answers) }
            id = UUID().uuidString
            return nil
        }
    }

    private func select(_ label: String, from options: [ApprovalOption]) throws -> RequestResponse {
        let matches = options.filter { $0.label == label }
        guard matches.count == 1, let option = matches.first else { throw RuntimeError("Choose an available Codex action.") }
        return .choose(optionID: option.id)
    }
}
