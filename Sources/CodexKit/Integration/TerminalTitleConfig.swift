import AgentKit
import Foundation

/// Ensures `tui.terminal_title` in the Codex `config.toml` lists `thread-id`, so `CodexThreadResolver` matches panes to
/// threads exactly.
///
/// Contract:
/// - `edit` is pure and textual: it keeps comments and formatting and changes only the `terminal_title` value (or adds
///   it, with the `[tui]` table when absent). Key unset: the TUI default items plus `thread-id`. Key set without
///   `thread-id`: `thread-id` appended. `thread-id` present: `.unchanged`.
/// - Forms it cannot edit safely (inline `tui = { ... }` table, a value that is not a string array) and an explicit
///   empty title (`[]`, a deliberate choice of the user) are `.refused` with the reason.
/// - `apply` edits the target of a symlinked config, keeps the file mode, and keeps one backup (content and mode)
///   beside the target, made before the first change only. It replaces the file atomically and redoes the edit when
///   the file changed while it edited, since Codex and `herdr integration install codex` write the same file.
public enum TerminalTitleConfig {
    public enum Edit: Sendable, Hashable {
        case unchanged
        case updated(String)
        case refused(reason: String)
    }

    public enum Status: Sendable, Hashable {
        /// The title lists `thread-id`.
        case installed
        /// The title lacks `thread-id`, or the config does not exist; `apply` adds it.
        case missing
        /// `apply` cannot add `thread-id`; the user must edit the config.
        case refused(reason: String)
    }

    static let defaultItems = ["activity", "thread-name", "project-name", "thread-id"]
    static let attempts = 3

    public static func configURL(codexHome: URL) -> URL { codexHome.appending(path: "config.toml") }

    public static func status(codexHome: URL) -> Status {
        let url = configURL(codexHome: codexHome).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            return .refused(reason: "cannot read \(url.path): \(error.localizedDescription)")
        }
        switch edit(text) {
        case .unchanged: return .installed
        case .updated: return .missing
        case let .refused(reason): return .refused(reason: reason)
        }
    }

    /// Edits the config of `codexHome`; returns whether the file changed. Throws `AgentError.rejected` with the reason
    /// for a refused edit, a failed read or write, or a file that kept changing. `beforeReplace` runs between writing
    /// the edit and replacing the config.
    @discardableResult
    public static func apply(codexHome: URL, beforeReplace: () -> Void = {}) throws -> Bool {
        let url = configURL(codexHome: codexHome).resolvingSymlinksInPath()
        return try ConfigFile.update(url, attempts: attempts, beforeReplace: beforeReplace) { original in
            switch edit(original.map { String(decoding: $0, as: UTF8.self) } ?? "") {
            case .unchanged: return nil
            case let .refused(reason): throw AgentError.rejected("Cannot edit \(url.path): \(reason)")
            case let .updated(updated): return Data(updated.utf8)
            }
        }
    }

    public static func edit(_ text: String) -> Edit {
        let lines = text.components(separatedBy: "\n")
        var table: String? = ""
        var tuiHeader: Int?
        var tuiEnd: Int?
        var rootDottedTUI: Int?
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let code = stripComment(line).trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("[") {
                if tuiHeader != nil, tuiEnd == nil { tuiEnd = index }
                table = tableName(code)
                if table == "tui" {
                    if tuiHeader != nil { return .refused(reason: "the [tui] table appears twice") }
                    tuiHeader = index
                }
                index += 1
                continue
            }
            if let (key, valueStart) = keyValue(code) {
                let path = [table, key].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ".")
                if path == "tui" { return .refused(reason: "tui is an inline table; add \"thread-id\" to its terminal_title by hand") }
                if table?.isEmpty == true, path.hasPrefix("tui.") { rootDottedTUI = index }
                if path == "tui.terminal_title" {
                    return editValue(lines: lines, at: index, valueStart: valueStart)
                }
            }
            index += 1
        }
        let entry = "terminal_title = \(render(defaultItems))"
        var result = lines
        if tuiHeader == nil, let rootDottedTUI {
            // `tui.x = ...` at the root defines the table; a `[tui]` header would define it twice.
            result.insert("tui." + entry, at: rootDottedTUI + 1)
        } else if let tuiHeader {
            var insertAt = tuiEnd ?? lines.count
            // Keep blank lines and comments that lead into the next table with that table.
            while insertAt > tuiHeader + 1, lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
                || lines[insertAt - 1].trimmingCharacters(in: .whitespaces).hasPrefix("#") && tuiEnd != nil {
                insertAt -= 1
            }
            result.insert(entry, at: insertAt)
        } else {
            while let last = result.last, last.trimmingCharacters(in: .whitespaces).isEmpty { result.removeLast() }
            if !result.isEmpty { result.append("") }
            result += ["[tui]", entry, ""]
        }
        return .updated(result.joined(separator: "\n"))
    }

    private static func editValue(lines: [String], at index: Int, valueStart: String) -> Edit {
        var collected = valueStart
        var end = index
        while !balanced(collected) {
            end += 1
            guard end < lines.count else { return .refused(reason: "tui.terminal_title has an unterminated array") }
            collected += "\n" + stripComment(lines[end])
        }
        guard let items = parseArray(collected) else {
            return .refused(reason: "tui.terminal_title is not an array of strings")
        }
        if items.contains("thread-id") { return .unchanged }
        if items.isEmpty {
            return .refused(reason: "tui.terminal_title is [], which turns the terminal title off; add \"thread-id\" to it by hand")
        }
        let closing = lines[end]
        guard let close = closing[..<(commentIndex(closing) ?? closing.endIndex)].lastIndex(of: "]") else {
            return .refused(reason: "tui.terminal_title has no closing bracket")
        }
        var result = lines
        let head = trimmingTrailingSpace(closing[..<close])
        if end != index, head.trimmingCharacters(in: .whitespaces).isEmpty {
            // Multi-line array closed on its own line: add an element line after the last element.
            var last = end - 1
            while last > index, stripComment(lines[last]).trimmingCharacters(in: .whitespaces).isEmpty { last -= 1 }
            result[last] = appendingComma(lines[last])
            let indent = last > index ? String(lines[last].prefix { $0 == " " || $0 == "\t" }) : "    "
            result.insert(indent + "\"thread-id\",", at: end)
        } else {
            let separator = head.hasSuffix(",") ? " " : ", "
            result[end] = head + separator + "\"thread-id\"" + closing[close...]
        }
        return .updated(result.joined(separator: "\n"))
    }

    static func trimmingTrailingSpace(_ text: Substring) -> String {
        String(text[..<(text.lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? text.startIndex)])
    }

    /// The line with a comma after its last element, before any trailing comment.
    static func appendingComma(_ line: String) -> String {
        let code = trimmingTrailingSpace(line[..<(commentIndex(line) ?? line.endIndex)])
        if code.hasSuffix(",") { return line }
        return code + "," + line[code.endIndex...]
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
