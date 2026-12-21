import AgentKit
import Foundation
import HerdrKit

/// The prompt input of the Claude Code TUI as drawn on the pane screen (Claude Code 2.1.326):
/// rows between two rule lines (`───`, the top one titled `─── name ─` in a renamed session) above the footer; the first row starts with `❯ `, continuation rows with two
/// spaces. Claude Code wraps long rows itself, so a row break is a newline or a soft wrap.
/// A dimmed suggestion (`Try "..."`) in an empty input is no text.
/// Pure.
public struct PromptInputBox: Sendable, Hashable {
    /// Rows as drawn, without marker and indentation; empty for an empty input.
    public var rows: [String]

    public init(rows: [String]) {
        self.rows = rows
    }

    public var isEmpty: Bool { rows.isEmpty }

    /// Rows joined by newlines; soft wraps become newlines too.
    public var text: String { rows.joined(separator: "\n") }

    /// The input shows `[Pasted text #N ...]` or `[Image #N]`, whose content the screen does not show.
    public var hasPlaceholders: Bool { text.contains(Self.placeholder) }

    /// The input box of `screen`, pane text with ANSI SGR sequences (`pane.read` with `format: "ansi"`).
    /// Nil when no input box shows (a dialog replaces it, or the pane runs no Claude Code prompt).
    public static func parse(screen: String) -> PromptInputBox? {
        // `\r\n` is one Character in Swift, so split on any line break.
        let lines = screen.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(StyledLine.init)
        let rules = lines.indices.filter { lines[$0].isRule }
        guard rules.count >= 2 else { return nil }
        let top = rules[rules.count - 2], bottom = rules[rules.count - 1]
        guard bottom - top > 1, let first = lines[top + 1].afterMarker() else { return nil }
        var rows = [first]
        for line in lines[(top + 2)..<bottom] {
            guard let row = line.continuation() else { return nil }
            rows.append(row)
        }
        let typed = rows.contains { row in row.characters.contains { !$0.dim && !$0.character.isWhitespace } }
        guard typed else { return PromptInputBox(rows: []) }
        return PromptInputBox(rows: rows.map(\.text))
    }

    /// Text for a chat draft that replaces the input; nil for an empty input.
    public struct Takeover: Sendable, Hashable {
        /// The prompt the input shows when it matches one in the transcript (a rewind restores the rewound prompt), with
        /// its pasted parts and line breaks; otherwise the rows as drawn.
        public var text: String
        /// Entry ID of the matched prompt.
        public var promptID: String?
    }

    /// The takeover of this input given the transcript `entries`; throws `PromptInputError.placeholders` when the input
    /// shows pasted content that matches no prompt, since the screen does not show that content.
    /// Matching ignores whitespace, since the screen does not tell a soft wrap from a newline; each
    /// `[Pasted text #N ...]` placeholder stands for one pasted part. The latest matching prompt wins. Prompts with
    /// images never match: a draft holds no images.
    public func takeover(entries: [TranscriptEntry]) throws(PromptInputError) -> Takeover? {
        try takeover(prompts: entries.lazy.compactMap { entry in
            if case let .userPrompt(prompt) = entry.content { (entry.id, prompt) } else { nil }
        })
    }

    /// `takeover(entries:)` over conversation items, which carry the transcript prompts under the same ids.
    public func takeover(items: [ConversationItem]) throws(PromptInputError) -> Takeover? {
        try takeover(prompts: items.lazy.compactMap { item in
            if case let .userPrompt(prompt) = item.content { (item.id, prompt) } else { nil }
        })
    }

    private func takeover(prompts: some BidirectionalCollection<(String, UserPrompt)>) throws(PromptInputError) -> Takeover? {
        guard !isEmpty else { return nil }
        let shown = Self.squeezed(text.replacing(Self.placeholder, with: ""))
        let pasted = text.matches(of: Self.placeholder).count
        for (id, prompt) in prompts.reversed() {
            guard !prompt.hasAttachments else { continue }
            let typed = prompt.parts.compactMap { part -> String? in
                if case let .typed(text) = part { return text }
                return nil
            }
            guard prompt.parts.count - typed.count == pasted, Self.squeezed(typed.joined()) == shown else { continue }
            return Takeover(text: prompt.text, promptID: id)
        }
        guard !hasPlaceholders else { throw .placeholders }
        return Takeover(text: text, promptID: nil)
    }

    private static var placeholder: Regex<(Substring, Substring)> { #/\[(Pasted text #\d+[^\]]*|Image #\d+)\]/# }

    private static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }
}

public enum PromptInputError: Error, Sendable, Hashable, LocalizedError {
    /// The input shows `[Pasted text #N ...]` or `[Image #N]` placeholders of content the app cannot recover.
    case placeholders

    public var errorDescription: String? {
        "The Claude Code input holds pasted content the app can't take over. Send or clear it in the Terminal view."
    }
}

/// One screen line with the dim state of each character; SGR sequences are interpreted, other escapes dropped.
private struct StyledLine {
    struct Styled {
        var character: Character
        var dim: Bool
    }

    var characters: [Styled] = []

    init(_ raw: Substring) {
        var dim = false
        var iterator = raw.makeIterator()
        while let character = iterator.next() {
            if character == "\u{1B}" {
                guard iterator.next() == "[" else { continue }
                var parameters = ""
                while let next = iterator.next() {
                    if next.isLetter {
                        if next == "m" { dim = Self.dim(after: parameters, was: dim) }
                        break
                    }
                    parameters.append(next)
                }
                continue
            }
            if character == "\r" { continue }
            characters.append(Styled(character: character == "\u{00A0}" ? " " : character, dim: dim))
        }
    }

    /// A rule line: starts with at least ten `─` and ends with `─`. The top rule of a renamed session carries the name
    /// near its end (`───── name ─`); transcript separators such as `─ Worked for 1s ───` start with one `─`.
    var isRule: Bool {
        let head = self.text.trimmingCharacters(in: .whitespaces).prefix(10)
        return head.count == 10 && head.allSatisfy { $0 == "─" } && self.text.last == "─"
    }

    var text: String {
        String(String(characters.map(\.character)).reversed().drop(while: \.isWhitespace).reversed())
    }

    /// The first row after the `❯` marker and one space, or nil when the line starts otherwise.
    func afterMarker() -> StyledLine? {
        guard characters.first?.character == "❯" else { return nil }
        var rest = characters.dropFirst()
        if rest.first?.character == " " { rest = rest.dropFirst() }
        return StyledLine(characters: Array(rest))
    }

    /// A continuation row after its two-space indentation; a blank line is an empty row. Nil for other lines.
    func continuation() -> StyledLine? {
        if characters.allSatisfy({ $0.character == " " }) { return StyledLine(characters: []) }
        guard characters.count >= 2, characters.prefix(2).allSatisfy({ $0.character == " " }) else { return nil }
        return StyledLine(characters: Array(characters.dropFirst(2)))
    }

    private init(characters: [Styled]) {
        self.characters = characters
    }

    private static func dim(after parameters: String, was dim: Bool) -> Bool {
        var dim = dim
        let codes = parameters.split(separator: ";", omittingEmptySubsequences: false)
        var index = codes.startIndex
        while index < codes.endIndex {
            switch codes[index] {
            case "", "0", "22": dim = false
            case "2": dim = true
            // Extended colors carry their own arguments: 38;5;n and 38;2;r;g;b (also 48, 58).
            case "38", "48", "58":
                let mode = index + 1 < codes.endIndex ? codes[index + 1] : ""
                index += mode == "5" ? 2 : mode == "2" ? 4 : 0
            default: break
            }
            index += 1
        }
        return dim
    }
}
