import AgentKit
import Foundation

/// The Codex TUI (0.177.4) as drawn on a pane screen read with ANSI styles (`pane.read` with `format: "ansi"`).
/// Observations: docs/research/codex.md, Q11 Composer On Screen. Pure.
///
/// Contract:
/// - `composer` is the input box between the last two rule lines (lines of `─` only); its first row starts with `› `,
///   continuation rows with two spaces. Nil when no such box shows: a view replaces the composer (`/status`, `/model`,
///   approvals, the Ctrl+C dialog) or a side panel splits the screen (`/diff`, `/agents`), which ends the rule lines
///   with or starts them with `│`.
/// - A composer whose text is all dim shows its placeholder (`Ask Codex to do anything`, or an example prompt) and is
///   empty.
/// - `footer` is the lines below the composer, empty without composer.
struct CodexScreen: Sendable, Hashable {
    struct Composer: Sendable, Hashable {
        /// Rows as drawn, without marker and indentation; empty for an empty composer.
        var rows: [String]
        /// A tall input scrolled inside the composer: the screen shows part of the text only (`↑` or `↓` at the right
        /// edge).
        var isClipped: Bool

        var isEmpty: Bool { rows.isEmpty }
        /// Rows joined by newlines; soft wraps become newlines too.
        var text: String { rows.joined(separator: "\n") }
        /// The composer shows `[Pasted Content N chars]`, whose content the screen does not show.
        var hasPlaceholders: Bool { text.contains(CodexScreen.pastePlaceholder) }
    }

    var composer: Composer?
    var footer: [String]

    init(ansi screen: String) {
        // `\r\n` is one Character in Swift, so split on any line break.
        let lines = screen.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { StyledText(ansi: String($0).replacingOccurrences(of: "\r", with: "")) }
        let rules = lines.indices.filter { Self.isRule(lines[$0].plain) }
        composer = nil
        footer = []
        guard rules.count >= 2 else { return }
        let top = rules[rules.count - 2], bottom = rules[rules.count - 1]
        guard bottom - top > 1, let rows = Self.rows(Array(lines[(top + 1)..<bottom])) else { return }
        composer = rows
        footer = lines[(bottom + 1)...].map { Self.trimmedTrailing($0.plain) }
    }

    /// Footer line 2 while the rewind picker is open (Esc Esc).
    var isBrowsingTranscript: Bool { footer.contains { Self.trimmedLeading($0).hasPrefix("Browsing transcript") } }

    /// Footer line 2 after a first Esc: the next Esc opens the rewind picker.
    var isRewindPrimed: Bool { footer.contains { Self.trimmedLeading($0).hasPrefix("esc again to edit previous message") } }

    /// Collaboration mode the footer shows (`SettingsMapper.collaboration` option id): `plan` with the `Plan mode`
    /// hint, else `default`; nil without composer.
    var collaborationMode: String? {
        guard composer != nil else { return nil }
        return footer.contains { $0.contains("Plan mode (") } ? "plan" : "default"
    }

    static var pastePlaceholder: Regex<Substring> { #/\[Pasted Content \d+ chars\]/# }

    /// Rule lines are at least 20 `─` wide and hold nothing else; transcript separators carry text, side panels a `│`.
    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 20 && trimmed.allSatisfy { $0 == "─" }
    }

    /// The composer rows between the rules; nil when the first row lacks the `›` marker or a later row its indentation.
    private static func rows(_ lines: [StyledText]) -> Composer? {
        var rows: [[StyledText.Span]] = []
        for (index, line) in lines.enumerated() {
            var spans = line.spans
            if index == 0 {
                guard drop(prefix: "›", from: &spans) else { return nil }
                _ = drop(prefix: " ", from: &spans)
            } else if !line.plain.allSatisfy({ $0 == " " }) {
                guard drop(prefix: "  ", from: &spans) else { return nil }
            } else {
                spans = []
            }
            rows.append(spans)
        }
        var clipped = false
        // The scroll marker is a dim arrow alone at the right edge; typed text is never dim.
        for index in rows.indices {
            guard let last = rows[index].last, last.style.dim else { continue }
            let trimmed = last.text.trimmingCharacters(in: .whitespaces)
            guard trimmed == "↑" || trimmed == "↓" else { continue }
            clipped = true
            rows[index].removeLast()
        }
        let typed = rows.contains { row in row.contains { !$0.style.dim && $0.text.contains { !$0.isWhitespace } } }
        guard typed else { return Composer(rows: [], isClipped: false) }
        var texts = rows.map { trimmedTrailing($0.map(\.text).joined()) }
        while texts.last?.isEmpty == true { texts.removeLast() }
        return Composer(rows: texts, isClipped: clipped)
    }

    /// Removes `prefix` from the start of the spans; false when they start otherwise.
    private static func drop(prefix: String, from spans: inout [StyledText.Span]) -> Bool {
        var remaining = Substring(prefix)
        while !remaining.isEmpty {
            guard let first = spans.first else { return false }
            if first.text.count <= remaining.count {
                guard remaining.hasPrefix(first.text) else { return false }
                remaining = remaining.dropFirst(first.text.count)
                spans.removeFirst()
            } else {
                guard first.text.hasPrefix(remaining) else { return false }
                spans[0].text = String(first.text.dropFirst(remaining.count))
                remaining = ""
            }
        }
        return true
    }

    private static func trimmedTrailing(_ text: String) -> String {
        String(text.reversed().drop { $0.isWhitespace }.reversed())
    }

    private static func trimmedLeading(_ text: String) -> Substring {
        text.drop { $0.isWhitespace }
    }
}

extension CodexScreen.Composer {
    /// Text for a chat draft that replaces the composer; nil for an empty composer.
    struct Takeover: Sendable, Hashable {
        /// The prompt the composer shows when it matches a known one (a rewind restores the rewound prompt), with its
        /// line breaks and pasted text; otherwise the rows as drawn.
        var text: String
    }

    /// The takeover of this composer given the known user `prompts` (item id and text, oldest first). Matching ignores
    /// whitespace, since the screen does not tell a soft wrap from a newline; each `[Pasted Content N chars]`
    /// placeholder stands for N characters. The latest match wins. Throws `CodexTerminalError.unreadableComposer` when
    /// nothing matches and the screen does not show the whole text (placeholders, a clipped tall input).
    func takeover(prompts: [(id: String, text: String)]) throws(CodexTerminalError) -> Takeover? {
        guard !isEmpty else { return nil }
        if let pattern = matcher() {
            for prompt in prompts.reversed() where (try? pattern.wholeMatch(in: Self.squeezed(prompt.text))) != nil {
                return Takeover(text: prompt.text)
            }
        }
        guard !hasPlaceholders, !isClipped else { throw .unreadableComposer }
        return Takeover(text: text)
    }

    /// Squeezed composer text as a pattern: typed text literally, a placeholder as any N characters of which the
    /// whitespace is squeezed out (so at most N), or any number of characters above `maxBoundedPaste`; nil when the
    /// pattern does not compile.
    private func matcher() -> Regex<AnyRegexOutput>? {
        var pattern = ""
        var rest = Substring(text)
        while let match = rest.firstMatch(of: CodexScreen.pastePlaceholder) {
            pattern += NSRegularExpression.escapedPattern(for: Self.squeezed(String(rest[..<match.range.lowerBound])))
            if let count = Int(match.output.filter(\.isNumber)), count <= Self.maxBoundedPaste {
                pattern += "[\\s\\S]{0,\(count)}"
            } else {
                pattern += "[\\s\\S]*"
            }
            rest = rest[match.range.upperBound...]
        }
        pattern += NSRegularExpression.escapedPattern(for: Self.squeezed(String(rest)))
        return try? Regex(pattern)
    }

    /// Largest paste a placeholder matches with a bounded quantifier; the regex engine traps on bounds from 100000.
    static let maxBoundedPaste = 10000

    static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }
}

/// Failure of a Codex terminal operation.
enum CodexTerminalError: Error, Sendable, Hashable, LocalizedError {
    /// The composer holds pasted content or more rows than it shows; the screen does not tell the whole text.
    case unreadableComposer
    /// Ctrl+C left text in the composer.
    case composerNotCleared
    /// A view, dialog or the rewind picker replaces the composer, so typed text would reach it.
    case composerHidden
    /// The composer holds text a typed command would join.
    case composerNotEmpty

    var errorDescription: String? {
        switch self {
        case .unreadableComposer:
            "The Codex input holds pasted or scrolled text the app can't take over. Send or clear it in the Terminal view."
        case .composerNotCleared: "The Codex input did not clear. Clear it in the Terminal view."
        case .composerHidden:
            "Codex shows a view or dialog in the terminal. Close it in the Terminal view, then send the command again."
        case .composerNotEmpty: "The Codex input holds text. Send or clear it in the Terminal view, then send the command again."
        }
    }
}
