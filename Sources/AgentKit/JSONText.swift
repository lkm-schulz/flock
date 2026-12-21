import Foundation
import HerdrKit

/// Text-preserving edits of a JSON config file that belongs to the user.
///
/// Contract:
/// - `edited(_:to:)` returns the text of a JSON object document changed so that the document equals `updated`. Members
///   whose value is unchanged keep their text byte for byte: key order, white space and number literals (`1.0`,
///   integers beyond 64 bits) survive. A changed member whose old and new values are both objects and whose new value
///   keeps every old key is edited member by member; a changed member whose old and new values are both arrays and whose
///   new value is at least as long is edited element by element by the same rules, new elements following the last one
///   with its indent; any other changed member gets the `serialized` text of its new value in place of the old text.
///   New members follow the last member, in key order, indented like their siblings.
/// - Members are only added or replaced: an `updated` that lacks a key of the document at its top level, or a document
///   that is not a JSON object, throws `AgentError.rejected`.
/// - `serialized(_:indent:)` prints a value with two-space indentation, keys in order, `"key": value`, and slashes
///   unescaped; `indent` prefixes every line after the first.
public enum JSONText {
    /// Removes one setting without reserializing adjacent values, including large numeric literals.
    package static func removing(_ path: [String], from data: Data) throws -> Data {
        guard !data.contains(0), try JSONValue.parse(data).objectValue != nil else {
            throw AgentError.rejected("Expected a UTF-8 JSON object")
        }
        let bytes = [UInt8](data)
        let scanner = Scanner(bytes: bytes)
        var start = scanner.skipSpace(from: 0)
        for (index, key) in path.enumerated() {
            guard bytes[start] == UInt8(ascii: "{") else { throw AgentError.rejected("Expected a JSON object") }
            let members = scanner.members(ofObjectAt: start).members
            guard let i = members.firstIndex(where: { $0.key == key }) else { return data }
            let member = members[i]
            if index == path.count - 1 {
                let lower = i > 0 ? members[i - 1].valueEnd : member.keyStart
                let upper = i == 0 && members.count > 1 ? members[1].keyStart : member.valueEnd
                return Data(bytes[..<lower] + bytes[upper...])
            }
            start = member.valueStart
        }
        return data
    }

    public static func edited(_ data: Data, to updated: JSONValue) throws -> Data {
        let original: JSONValue
        do {
            original = try JSONValue.parse(data)
        } catch {
            throw AgentError.rejected("The file is not valid JSON")
        }
        guard let old = original.objectValue, let new = updated.objectValue else {
            throw AgentError.rejected("The file is not a JSON object")
        }
        if old.keys.contains(where: { new[$0] == nil }) {
            throw AgentError.rejected("Removing members is not supported")
        }
        let bytes = [UInt8](data)
        let scanner = Scanner(bytes: bytes)
        let start = scanner.skipSpace(from: 0)
        let end = scanner.valueEnd(from: start)
        let object = try scanner.rewrite(objectAt: start, old: old, new: new)
        return Data(bytes[..<start] + object + bytes[end...])
    }

    public static func serialized(_ value: JSONValue, indent: String = "") -> String {
        switch value {
        case .null: return "null"
        case let .bool(value): return value ? "true" : "false"
        case let .int(value): return String(value)
        case let .double(value): return encoded(value)
        case let .string(value): return encoded(value)
        case let .array(values):
            if values.isEmpty { return "[]" }
            let inner = indent + "  "
            return "[\n" + values.map { inner + serialized($0, indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case let .object(members):
            if members.isEmpty { return "{}" }
            let inner = indent + "  "
            return "{\n" + members.keys.sorted().map { key in
                inner + member(key, members[key] ?? .null, indent: inner)
            }.joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    static func member(_ key: String, _ value: JSONValue, indent: String) -> String {
        "\(encoded(key)): \(serialized(value, indent: indent))"
    }

    private static func encoded(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        // Strings and finite doubles always encode; a non-finite double has no JSON form.
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    /// Byte positions in a document that `JSONValue.parse` accepted, so the scan assumes valid JSON.
    private struct Scanner {
        let bytes: [UInt8]

        struct Member {
            var key: String
            var keyStart: Int
            var valueStart: Int
            var valueEnd: Int
        }

        func skipSpace(from index: Int) -> Int {
            var index = index
            while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
            return index
        }

        func stringEnd(from index: Int) -> Int {
            var index = index + 1
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
            }
            return index + 1
        }

        func valueEnd(from index: Int) -> Int {
            switch bytes[index] {
            case UInt8(ascii: "\""):
                return stringEnd(from: index)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var depth = 0
                var index = index
                while index < bytes.count {
                    switch bytes[index] {
                    case UInt8(ascii: "\""):
                        index = stringEnd(from: index)
                        continue
                    case UInt8(ascii: "{"), UInt8(ascii: "["):
                        depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"):
                        depth -= 1
                        if depth == 0 { return index + 1 }
                    default:
                        break
                    }
                    index += 1
                }
                return index
            default:
                var index = index
                while index < bytes.count, !",}] \n\r\t".utf8.contains(bytes[index]) { index += 1 }
                return index
            }
        }

        /// Members of the object starting at `start`, and the index of its closing brace.
        func members(ofObjectAt start: Int) -> (members: [Member], close: Int) {
            var members: [Member] = []
            var index = skipSpace(from: start + 1)
            while bytes[index] != UInt8(ascii: "}") {
                let keyStart = index
                let keyEnd = stringEnd(from: keyStart)
                let key = (try? JSONValue.parse(Data(bytes[keyStart..<keyEnd])))?.stringValue ?? ""
                let valueStart = skipSpace(from: skipSpace(from: keyEnd) + 1)
                let valueEnd = valueEnd(from: valueStart)
                members.append(Member(key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: valueEnd))
                index = skipSpace(from: valueEnd)
                if bytes[index] == UInt8(ascii: ",") { index = skipSpace(from: index + 1) }
            }
            return (members, index)
        }

        /// White space between the last line break before `index` and `index`; nil when that text is not blank (the
        /// value does not start its line).
        func lineIndent(at index: Int) -> String? {
            var start = index
            while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
            let prefix = bytes[start..<index]
            return prefix.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) ? String(decoding: prefix, as: UTF8.self) : nil
        }

        func leadingSpace(ofLineAt index: Int) -> String {
            var start = index
            while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
            var end = start
            while end < index, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }

        /// Text of `new` in place of the value `old` at `start`; `indent` is the indent of the line the value starts on.
        func rewrite(valueAt start: Int, old: JSONValue, new: JSONValue, indent: String) throws -> [UInt8] {
            if let oldObject = old.objectValue, let newObject = new.objectValue,
               oldObject.keys.allSatisfy({ newObject[$0] != nil }) {
                return try rewrite(objectAt: start, old: oldObject, new: newObject)
            }
            if case let .array(oldElements) = old, case let .array(newElements) = new, !oldElements.isEmpty,
               newElements.count >= oldElements.count {
                return try rewrite(arrayAt: start, old: oldElements, new: newElements)
            }
            return Array(serialized(new, indent: indent).utf8)
        }

        /// Elements of the array starting at `start` (value ranges), and the index of its closing bracket.
        func elements(ofArrayAt start: Int) -> (elements: [Range<Int>], close: Int) {
            var elements: [Range<Int>] = []
            var index = skipSpace(from: start + 1)
            while bytes[index] != UInt8(ascii: "]") {
                let end = valueEnd(from: index)
                elements.append(index..<end)
                index = skipSpace(from: end)
                if bytes[index] == UInt8(ascii: ",") { index = skipSpace(from: index + 1) }
            }
            return (elements, index)
        }

        func rewrite(arrayAt start: Int, old: [JSONValue], new: [JSONValue]) throws -> [UInt8] {
            let (elements, close) = elements(ofArrayAt: start)
            var output: [UInt8] = []
            var copied = start
            for (index, range) in elements.enumerated() where new[index] != old[index] {
                output += bytes[copied..<range.lowerBound]
                output += try rewrite(
                    valueAt: range.lowerBound, old: old[index], new: new[index],
                    indent: lineIndent(at: range.lowerBound) ?? leadingSpace(ofLineAt: range.lowerBound)
                )
                copied = range.upperBound
            }
            guard let last = elements.last, new.count > old.count else { return output + bytes[copied...close] }
            output += bytes[copied..<last.upperBound]
            let indent = lineIndent(at: last.lowerBound)
            let separator = indent.map { ",\n" + $0 } ?? ", "
            for value in new[old.count...] {
                output += Array((separator + serialized(value, indent: indent ?? "")).utf8)
            }
            output += bytes[last.upperBound...close]
            return output
        }

        func rewrite(objectAt start: Int, old: [String: JSONValue], new: [String: JSONValue]) throws -> [UInt8] {
            let (members, close) = members(ofObjectAt: start)
            var output: [UInt8] = []
            var copied = start
            for member in members {
                guard let value = new[member.key], value != old[member.key] else { continue }
                output += bytes[copied..<member.valueStart]
                output += try rewrite(
                    valueAt: member.valueStart, old: old[member.key] ?? .null, new: value,
                    indent: lineIndent(at: member.keyStart) ?? ""
                )
                copied = member.valueEnd
            }
            let added = new.keys.filter { old[$0] == nil }.sorted()
            guard !added.isEmpty else { return output + bytes[copied...close] }
            if let last = members.last {
                output += bytes[copied..<last.valueEnd]
                let indent = lineIndent(at: last.keyStart)
                let separator = indent.map { ",\n" + $0 } ?? ", "
                for key in added {
                    output += Array((separator + member(key, new[key] ?? .null, indent: indent ?? "")).utf8)
                }
                output += bytes[last.valueEnd...close]
            } else {
                let outer = leadingSpace(ofLineAt: start)
                let indent = outer + "  "
                let body = added.map { indent + member($0, new[$0] ?? .null, indent: indent) }.joined(separator: ",\n")
                output += Array(("{\n" + body + "\n" + outer + "}").utf8)
            }
            return output
        }
    }
}
