import Foundation

/// Line-level reading of the plain TOML that Codex and users write in `config.toml`, for edits that keep comments and
/// formatting. Pure.
enum TOMLText {
    static func trimmingTrailingSpace(_ text: Substring) -> String {
        String(text[..<(text.lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? text.startIndex)])
    }

    static func tableName(_ code: String) -> String? {
        guard !code.hasPrefix("[["), let close = code.firstIndex(of: "]") else { return nil }
        return code[code.index(after: code.startIndex)..<close].trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\"", with: "")
    }

    /// Key (dotted keys joined by `.`, quotes removed) and the raw value text of a `key = value` line.
    static func keyValue(_ code: String) -> (String, String)? {
        guard let equals = code.firstIndex(of: "=") else { return nil }
        let key = code[..<equals].split(separator: ".").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }.joined(separator: ".")
        guard !key.isEmpty else { return nil }
        return (key, code[code.index(after: equals)...].trimmingCharacters(in: .whitespaces))
    }

    static func commentIndex(_ line: String) -> String.Index? {
        var quote: Character?
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#" {
                return index
            }
        }
        return nil
    }

    static func stripComment(_ line: String) -> String {
        commentIndex(line).map { String(line[..<$0]) } ?? line
    }

    static func balanced(_ value: String) -> Bool {
        var depth = 0
        var quote: Character?
        for character in value {
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "[" {
                depth += 1
            } else if character == "]" {
                depth -= 1
            }
        }
        return depth <= 0
    }

    /// Strings of a flat TOML array; nil for anything else.
    static func parseArray(_ value: String) -> [String]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        var items: [String] = []
        var rest = Substring(trimmed.dropFirst().dropLast())
        while true {
            rest = rest.drop { $0.isWhitespace || $0.isNewline }
            if rest.isEmpty { return items }
            guard let open = rest.first, open == "\"" || open == "'" else { return nil }
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: open) else { return nil }
            items.append(String(rest[..<close]))
            rest = rest[rest.index(after: close)...].drop { $0.isWhitespace || $0.isNewline }
            if rest.isEmpty { return items }
            guard rest.first == "," else { return nil }
            rest = rest.dropFirst()
        }
    }

    static func render(_ items: [String]) -> String {
        "[" + items.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }
}
