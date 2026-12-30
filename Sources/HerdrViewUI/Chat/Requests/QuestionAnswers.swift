import AgentKit
import Foundation

/// Answers being given to a questions request: chosen option labels and "Other" text per question id.
struct QuestionAnswers: Hashable {
    private(set) var selected: [String: [String]] = [:]
    /// Free text per question; non-empty text counts as an answer.
    var other: [String: String] = [:]

    mutating func copyAnswer(for question: Question, from source: QuestionAnswers) {
        selected[question.id] = source.selected[question.id]
        other[question.id] = source.other[question.id]
    }

    func isSelected(_ label: String, in question: Question) -> Bool {
        selected[question.id]?.contains(label) ?? false
    }

    /// Single-select: `label` replaces the choice and clears "Other". Multi-select: `label` toggles.
    mutating func toggle(_ label: String, in question: Question) {
        var labels = selected[question.id] ?? []
        if question.multiSelect {
            if let index = labels.firstIndex(of: label) { labels.remove(at: index) } else { labels.append(label) }
        } else {
            labels = question.formRequired == false && labels == [label] ? [] : [label]
            other[question.id] = nil
        }
        selected[question.id] = labels
    }

    /// Single-select: typing "Other" text replaces the chosen option.
    mutating func setOther(_ text: String, in question: Question) {
        other[question.id] = text
        if !question.multiSelect, !text.isEmpty { selected[question.id] = [] }
    }

    /// The `RequestResponse.answer` payload once every required question has an answer.
    /// Labels follow option order; "Other" text comes last.
    func answers(for questions: [Question]) -> [String: [String]]? {
        var result: [String: [String]] = [:]
        for question in questions {
            let chosen = selected[question.id] ?? []
            var labels = question.options.map(\.label).filter(chosen.contains)
            if question.formRequired != nil, question.options.isEmpty {
                let text = other[question.id] ?? ""
                if !text.isEmpty || question.formRequired == true { labels.append(text) }
            } else if let text = other[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty, !labels.contains(text) {
                labels.append(text)
            }
            if labels.isEmpty, question.formRequired == false { continue }
            guard !labels.isEmpty || (question.formRequired == true && question.multiSelect) else { return nil }
            result[question.id] = labels
        }
        return result
    }
}
