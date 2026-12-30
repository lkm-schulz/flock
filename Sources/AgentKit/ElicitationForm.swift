import Foundation
import HerdrKit

/// The flat form schema shared by MCP and Agent Client Protocol elicitation.
package struct ElicitationForm: Sendable, Hashable {
    package let questions: [Question]
    private let properties: [String: JSONValue]

    package init?(_ params: JSONValue, server: String? = nil) {
        guard params["mode"] == "form", let schema = params["requestedSchema"],
              let fields = schema["properties"]?.objectValue, !fields.isEmpty else { return nil }
        let required = schema["required"] ?? .null
        guard required == .null || required.arrayValue != nil else { return nil }
        let keys = required.arrayValue ?? []
        guard keys.allSatisfy({ $0.stringValue.map(fields.keys.contains) == true }) else { return nil }
        var result: [Question] = []
        for (id, field) in fields.sorted(by: { $0.key < $1.key }) {
            guard let type = field["type"]?.stringValue, Self.supports(field, type: type),
                  let choices = Self.options(field, type: type) else { return nil }
            let title = field["title"]?.stringValue ?? id
            let message = params["message"]?.stringValue ?? ""
            let detail = field["description"]?.stringValue ?? title
            let format = field["format"]?.stringValue
            guard format == nil || ["email", "uri", "date", "date-time"].contains(format) else { return nil }
            let hint = format ?? (["integer", "number"].contains(type) ? type : nil)
            let header = [server, title, hint].compactMap { $0 }.joined(separator: " · ")
            result.append(Question(
                id: id, header: header, question: [message, detail].filter { !$0.isEmpty }.joined(separator: "\n"),
                options: choices, multiSelect: type == "array", allowsOther: choices.isEmpty, formRequired: keys.contains(.string(id))
            ))
        }
        questions = result
        properties = fields
    }

    // Reject constraints we cannot enforce before offering the user an acceptance action.
    private static func supports(_ field: JSONValue, type: String) -> Bool {
        guard let keys = field.objectValue?.keys else { return false }
        let common: Set<String> = ["type", "title", "description", "default"]
        func accepts(_ extra: Set<String>) -> Bool { Set(keys).isSubset(of: common.union(extra)) }
        func bounds(_ lower: String, _ upper: String, counts: Bool = false) -> Bool {
            let limits = [field[lower], field[upper]].compactMap { $0 }.filter { $0 != .null }
            guard limits.allSatisfy({ counts ? ($0.intValue ?? -1) >= 0 : decimal($0) != nil }) else { return false }
            if let min = field[lower].flatMap(decimal), let max = field[upper].flatMap(decimal) { return min <= max }
            return true
        }
        switch type {
        case "integer", "number":
            return accepts(["minimum", "maximum"]) && bounds("minimum", "maximum")
        case "boolean":
            return accepts([])
        case "string":
            return accepts(["minLength", "maxLength", "format", "enum", "enumNames", "oneOf"])
                && bounds("minLength", "maxLength", counts: true)
                && (field["format"] == nil || field["format"] == .null || field["format"]?.stringValue != nil)
        case "array":
            guard let items = field["items"]?.objectValue, items["type"] == nil || items["type"] == "string",
                  Set(items.keys).isSubset(of: ["type", "enum", "anyOf"]) else { return false }
            return accepts(["minItems", "maxItems", "items"]) && bounds("minItems", "maxItems", counts: true)
        default: return false
        }
    }

    private static func decimal(_ value: JSONValue) -> Decimal? {
        switch value {
        case let .int(n): Decimal(n)
        case let .double(n) where n.isFinite: Decimal(string: String(n), locale: Locale(identifier: "en_US_POSIX"))
        default: nil
        }
    }

    private static func matches(_ text: String, format: String?) -> Bool {
        switch format {
        case "email":
            return text.wholeMatch(of: #/[^@\s.]+(?:\.[^@\s.]+)*@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*/#) != nil
        case "uri":
            guard let url = URL(string: text, encodingInvalidCharacters: false), let scheme = url.scheme else { return false }
            return !["http", "https"].contains(scheme.lowercased()) || url.host()?.isEmpty == false
        case "date", "date-time":
            guard let date = text.prefixMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})/#),
                  DateComponents(calendar: Calendar(identifier: .gregorian), year: Int(date.1),
                                 month: Int(date.2), day: Int(date.3)).isValidDate else { return false }
            let suffix = text[date.range.upperBound...]
            if format == "date" { return suffix.isEmpty }
            return suffix.wholeMatch(of: #/[Tt](?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:[Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/#) != nil
        default: return format == nil
        }
    }

    private static func options(_ field: JSONValue, type: String) -> [Question.Option]? {
        if type == "boolean" { return [.init(label: "Yes"), .init(label: "No")] }
        let values = type == "array" ? field["items"] : field
        guard let values else { return nil }
        var choices: [Question.Option] = []
        if let options = values["enum"] {
            guard let labels = options.arrayValue, !labels.isEmpty else { return nil }
            let names = values["enumNames"]?.arrayValue
            for (index, label) in labels.enumerated() {
                guard let value = label.stringValue else { return nil }
                let description = names.flatMap { $0.indices.contains(index) ? $0[index].stringValue : nil }
                choices.append(.init(label: value, description: description))
            }
        } else if let options = values["oneOf"] ?? values["anyOf"] {
            guard let labels = options.arrayValue, !labels.isEmpty else { return nil }
            for option in labels {
                guard let value = option["const"]?.stringValue else { return nil }
                choices.append(.init(label: value, description: option["title"]?.stringValue))
            }
        }
        guard type != "array" || !choices.isEmpty, Set(choices.map(\.label)).count == choices.count else { return nil }
        return choices
    }

    package func response(_ answers: [String: [String]]) throws -> JSONValue {
        guard answers.keys.allSatisfy(properties.keys.contains) else { throw AgentError.invalidResponse("Unknown form field.") }
        var content: [String: JSONValue] = [:]
        for question in questions {
            let id = question.id
            if answers[id] == nil, question.formRequired == false { continue }
            let invalid = AgentError.invalidResponse("Enter a valid answer for \(question.header).")
            guard let field = properties[id], let values = answers[id], values.count == 1 || question.multiSelect,
                  question.allowsOther || Set(values).isSubset(of: Set(question.options.map(\.label))) else { throw invalid }
            func check(_ number: Decimal, _ lower: String, _ upper: String) throws {
                if let min = field[lower].flatMap(Self.decimal), number < min {
                    throw AgentError.invalidResponse("\(question.header) requires at least \(min).")
                }
                if let max = field[upper].flatMap(Self.decimal), number > max {
                    throw AgentError.invalidResponse("\(question.header) allows at most \(max).")
                }
            }
            if question.multiSelect {
                guard Set(values).count == values.count else { throw invalid }
                try check(Decimal(values.count), "minItems", "maxItems")
                content[id] = .array(values.map(JSONValue.string))
                continue
            }
            let value = values[0]
            switch field["type"] {
            case "integer", "number":
                // Keep 64-bit identifiers exact and reject decimal inputs the wire representation would round.
                let encoded: JSONValue
                if let integer = Int(value) {
                    encoded = .int(integer)
                } else {
                    guard field["type"] == "number", let number = Double(value), number.isFinite,
                          value.wholeMatch(of: #/[+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/#) != nil,
                          let entered = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
                          entered == Self.decimal(.double(number)) else { throw invalid }
                    encoded = .double(number)
                }
                guard let number = Self.decimal(encoded) else { throw invalid }
                try check(number, "minimum", "maximum")
                content[id] = encoded
            case "boolean": content[id] = .bool(value == "Yes")
            default:
                guard Self.matches(value, format: field["format"]?.stringValue) else { throw invalid }
                try check(Decimal(value.unicodeScalars.count), "minLength", "maxLength")
                content[id] = .string(value)
            }
        }
        return ["action": "accept", "content": .object(content)]
    }
}
