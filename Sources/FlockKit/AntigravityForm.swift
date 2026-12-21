import AgentKit
import Foundation
import HerdrKit

struct AntigravityForm {
    let questions: [Question]
    private let properties: [String: JSONValue]
    private let required: Set<String>

    init?(_ params: JSONValue) {
        guard params["mode"]?.stringValue == "form", let schema = params["requestedSchema"],
              let fields = schema["properties"]?.objectValue, !fields.isEmpty else { return nil }
        let required = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        var result: [Question] = []
        for (id, field) in fields.sorted(by: { $0.key < $1.key }) {
            let type = field["type"]?.stringValue
            guard ["string", "boolean", "integer", "number", "array"].contains(type),
                  field["format"]?.stringValue != "password" else { return nil }
            let values = field["items"] ?? field
            var choices = (values["enum"]?.arrayValue ?? []).compactMap { $0.stringValue.map { Question.Option(label: $0) } }
            for option in values["oneOf"]?.arrayValue ?? values["anyOf"]?.arrayValue ?? [] {
                guard let value = option["const"]?.stringValue else { return nil }
                choices.append(.init(label: value, description: option["title"]?.stringValue))
            }
            if type == "array", choices.isEmpty { return nil }
            if type == "boolean" { choices = [.init(label: "Yes"), .init(label: "No")] }
            let title = field["title"]?.stringValue ?? id
            let message = params["message"]?.stringValue ?? ""
            let detail = field["description"]?.stringValue ?? title
            result.append(Question(
                id: id, header: title, question: [message, detail].filter { !$0.isEmpty }.joined(separator: "\n"),
                options: choices, multiSelect: type == "array", allowsOther: choices.isEmpty, formRequired: required.contains(id)
            ))
        }
        questions = result
        properties = fields
        self.required = required
    }

    func response(_ answers: [String: [String]]) throws -> JSONValue {
        var content: [String: JSONValue] = [:]
        for question in questions {
            let id = question.id
            let values = answers[id] ?? []
            if values.isEmpty, !required.contains(id) { continue }
            let invalid = AgentError.invalidResponse("Enter a valid answer for \(question.header).")
            guard let value = values.first, values.count == 1 || question.multiSelect,
                  question.allowsOther || Set(values).isSubset(of: Set(question.options.map(\.label))) else { throw invalid }
            switch properties[id]?["type"]?.stringValue {
            case "integer":
                guard let number = Int(value) else { throw invalid }
                content[id] = .int(number)
            case "number":
                guard let number = Double(value), number.isFinite else { throw invalid }
                content[id] = .double(number)
            case "boolean": content[id] = .bool(value == "Yes")
            case "array": content[id] = .array(values.map(JSONValue.string))
            default: content[id] = .string(value)
            }
        }
        guard required.isSubset(of: content.keys) else { throw AgentError.invalidResponse("Answer each required question.") }
        return ["action": "accept", "content": .object(content)]
    }
}
