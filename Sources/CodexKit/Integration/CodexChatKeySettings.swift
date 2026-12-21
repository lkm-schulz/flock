import AgentKit
import Foundation
import KeymapKit

/// `ChatKeySettings` over the pager keymap of the Codex TUI: the `[tui.keymap.pager]` table of `$CODEX_HOME/config.toml`
/// (`docs/research/chat-keys.md`).
///
/// Mapping: `scroll_up`, `scroll_down`, `half_page_up`, `half_page_down`, `page_up`, `page_down`, `jump_top` and
/// `jump_bottom` to the scroll actions of the chat. Codex has no setting for interrupt and exit.
///
/// Rules, on top of the `ChatKeySettings` contract:
/// - A field takes a key string or an array of them; `[]` unbinds. Keys use Codex syntax (`ctrl-u`, `page-down`, at
///   most two strokes). A key `read` cannot map (`leader` sequences, unknown names) is left out.
/// - `write` replaces the value of a field in place, keeping its line, key spelling and trailing comment, and adds a
///   missing field at the end of `[tui.keymap.pager]`, creating the table at the end of the file when absent. Forms it
///   cannot edit safely are refused with the reason: an inline table (`tui = {...}`, `keymap = {...}`, `pager = {...}`)
///   or dotted keys under `tui.keymap.pager` outside its own table header when a new field is needed.
/// - The text scan expects the plain TOML that Codex and users write: one table header per line, basic or literal
///   strings without escapes.
public struct CodexChatKeySettings: ChatKeySettings {
    public let codexHome: URL

    public init(codexHome: URL) {
        self.codexHome = codexHome
    }

    static let table = "tui.keymap.pager"

    static let fields: [(field: String, action: ChatKeyAction)] = [
        ("scroll_up", .lineUp), ("scroll_down", .lineDown), ("half_page_up", .halfPageUp),
        ("half_page_down", .halfPageDown), ("page_up", .pageUp), ("page_down", .pageDown),
        ("jump_top", .top), ("jump_bottom", .bottom),
    ]

    /// Codex defaults (`codex-rs/tui/src/keymap.rs`, Codex 0.174.0).
    static let defaults: [ChatKeyAction: [String]] = [
        .lineUp: ["up", "k"], .lineDown: ["down", "j"],
        .pageUp: ["page-up", "shift-space", "ctrl-b"], .pageDown: ["page-down", "space", "ctrl-f"],
        .halfPageUp: ["ctrl-u"], .halfPageDown: ["ctrl-d"],
        .top: ["home"], .bottom: ["end"],
    ]

    public var url: URL { TerminalTitleConfig.configURL(codexHome: codexHome) }

    public var configPath: String { (url.path as NSString).abbreviatingWithTildeInPath }

    public var actions: [ChatKeyAction] { ChatKeyAction.allCases.filter { action in Self.fields.contains { $0.action == action } } }

    public func canExpress(_ sequence: [KeyChord]) -> Bool {
        (1...2).contains(sequence.count) && sequence.allSatisfy { Self.text($0) != nil }
    }

    public func read() throws -> [ChatKeyAction: [[KeyChord]]] {
        let text = try ConfigFile.contents(of: url).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let scan = try Self.scan(text, path: configPath)
        var result: [ChatKeyAction: [[KeyChord]]] = [:]
        for (field, action) in Self.fields {
            let keys = scan.values[field]?.keys ?? Self.defaults[action] ?? []
            var sequences: [[KeyChord]] = []
            for sequence in keys.compactMap(Self.sequence) where !sequences.contains(sequence) { sequences.append(sequence) }
            result[action] = sequences
        }
        return result
    }

    @discardableResult
    public func write(_ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> Bool {
        let path = configPath
        return try ConfigFile.update(url) { data in
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let updated = try Self.edited(text, bindings, path: path)
            return updated == text ? nil : Data(updated.utf8)
        }
    }

    /// `text` with the pager fields of `bindings` set; pure.
    static func edited(_ text: String, _ bindings: [ChatKeyAction: [[KeyChord]]], path: String) throws -> String {
        let scan = try scan(text, path: path)
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        let changes = fields.compactMap { field, action -> (field: String, current: Value?, rendered: String)? in
            guard let sequences = bindings[action] else { return nil }
            let keys = sequences.compactMap { sequence -> String? in
                let strokes = sequence.compactMap(Self.text)
                return strokes.count == sequence.count ? strokes.joined(separator: " ") : nil
            }
            let current = scan.values[field]
            let applied = (current?.keys ?? defaults[action] ?? []).compactMap(Self.sequence)
            guard applied != sequences.map({ $0.map(\.normalized) }) else { return nil }
            return (field, current, TerminalTitleConfig.render(keys))
        }
        // Line ranges of the original text with their new lines, applied bottom-up so earlier ranges stay valid.
        var edits: [(range: Range<Int>, lines: [String])] = changes.compactMap { change in
            guard let current = change.current else { return nil }
            let first = lines[current.start]
            let last = lines[current.end]
            let comment = TerminalTitleConfig.commentIndex(last).map { " " + last[$0...] } ?? ""
            let head = TerminalTitleConfig.trimmingTrailingSpace(first[..<(first.firstIndex(of: "=") ?? first.endIndex)])
            return (current.start..<(current.end + 1), [head + " = " + change.rendered + comment])
        }
        let missing = changes.filter { $0.current == nil }.map { "\($0.field) = \($0.rendered)" }
        var appended: [String] = []
        if !missing.isEmpty {
            if let header = scan.header {
                var insertAt = scan.tableEnd ?? lines.count
                // Blank lines and comments that lead into the next table stay with that table.
                while insertAt > header + 1, isBlankOrComment(lines[insertAt - 1]) { insertAt -= 1 }
                edits.append((insertAt..<insertAt, missing))
            } else if scan.dotted {
                throw rejected(path, "\(table) keys are set with dotted keys; add the missing ones by hand")
            } else {
                appended = ["[\(table)]"] + missing + [""]
            }
        }
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            lines.replaceSubrange(edit.range, with: edit.lines)
        }
        if !appended.isEmpty {
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines += appended
        }
        return lines.joined(separator: "\n")
    }

    struct Value: Equatable {
        var keys: [String]
        /// First and last line of the `key = value` entry.
        var start: Int
        var end: Int
    }

    struct Scan {
        var values: [String: Value] = [:]
        /// Line of the `[tui.keymap.pager]` header.
        var header: Int?
        /// Line of the next table header after it.
        var tableEnd: Int?
        /// Whether a pager field is set with a dotted key outside the pager table.
        var dotted = false
    }

    static func scan(_ text: String, path: String) throws -> Scan {
        let lines = text.components(separatedBy: "\n")
        var scan = Scan()
        var table = ""
        var index = 0
        while index < lines.count {
            let code = TerminalTitleConfig.stripComment(lines[index]).trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("[") {
                if scan.header != nil, scan.tableEnd == nil { scan.tableEnd = index }
                table = TerminalTitleConfig.tableName(code) ?? ""
                if table == Self.table {
                    if scan.header != nil { throw rejected(path, "the [\(Self.table)] table appears twice") }
                    scan.header = index
                }
                index += 1
                continue
            }
            guard let (key, valueStart) = TerminalTitleConfig.keyValue(code) else {
                index += 1
                continue
            }
            let full = table.isEmpty ? key : table + "." + key
            if ["tui", "tui.keymap", Self.table].contains(full) {
                throw rejected(path, "\(full) is an inline table; edit its pager keys by hand")
            }
            var collected = valueStart
            var end = index
            while !TerminalTitleConfig.balanced(collected), end + 1 < lines.count {
                end += 1
                collected += "\n" + TerminalTitleConfig.stripComment(lines[end])
            }
            if full.hasPrefix(Self.table + "."), let field = fields.first(where: { full == Self.table + "." + $0.field })?.field {
                guard let keys = try? parseValue(collected) else {
                    throw rejected(path, "\(full) is not a key string or an array of them")
                }
                scan.values[field] = Value(keys: keys, start: index, end: end)
                if table != Self.table { scan.dotted = true }
            }
            index = end + 1
        }
        return scan
    }

    static func parseValue(_ value: String) throws -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let quote = trimmed.first, quote == "\"" || quote == "'", trimmed.count >= 2, trimmed.last == quote {
            let inner = trimmed.dropFirst().dropLast()
            if !inner.contains(quote) { return [String(inner)] }
        }
        if let items = TerminalTitleConfig.parseArray(trimmed) { return items }
        throw AgentError.rejected("not a key string")
    }

    private static func isBlankOrComment(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    private static func rejected(_ path: String, _ reason: String) -> AgentError {
        AgentError.rejected("Cannot edit \(path): \(reason)")
    }

    // MARK: Key syntax

    /// The chord sequence of a Codex key spec (`ctrl-x ctrl-s`); nil for `leader` specs and unknown keys.
    static func sequence(_ spec: String) -> [KeyChord]? {
        let strokes = spec.split(whereSeparator: \.isWhitespace)
        guard (1...2).contains(strokes.count) else { return nil }
        var sequence: [KeyChord] = []
        for stroke in strokes {
            guard let chord = chord(String(stroke)) else { return nil }
            sequence.append(chord)
        }
        return sequence
    }

    static func chord(_ stroke: String) -> KeyChord? { CodexKeymap.chord(stroke) }

    /// Codex syntax of a chord (`ctrl-alt-page-up`); nil when Codex has no name for the key.
    static func text(_ chord: KeyChord) -> String? { CodexKeymap.keyText(chord) }
}
