import CoreGraphics

/// Long message text shortened to its first and last lines, so a chat row keeps a bounded height.
/// Liquid Glass stops drawing above 16384 px (`BubbleShape.maxGlassHeight(scale:)`), and SwiftUI `Text` lays out the
/// whole string, so a pasted crash log in full loses its bubble and slows the chat.
struct TextFold: Equatable {
    /// First `shownLines` lines, each cut to `maxLineLength` characters.
    let head: String
    /// Last `shownLines` lines after the head, each cut to `maxLineLength` characters; empty when no line follows the head.
    let tail: String
    /// Lines between head and tail.
    let hiddenLines: Int

    /// Text with more lines folds.
    static let maxLines = 100
    /// Text with more UTF-8 bytes folds, so a few very long lines fold as well; bytes are counted without a full scan of
    /// the characters.
    static let maxBytes = 12000
    static let shownLines = 6
    static let maxLineLength = 400

    /// Nil when `text` fits in a chat row whole.
    init?(_ text: String) {
        guard Self.lineCount(text) > Self.maxLines || text.utf8.count > Self.maxBytes else { return nil }
        // "\r\n" is one Character, so splitting on "\n" alone would leave CRLF text one line.
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        let headCount = min(Self.shownLines, lines.count)
        let tailCount = min(Self.shownLines, lines.count - headCount)
        head = Self.joined(lines.prefix(headCount))
        tail = Self.joined(lines.suffix(tailCount))
        hiddenLines = lines.count - headCount - tailCount
    }

    /// Lines of `text` separated by LF or CRLF; 1 for empty text.
    static func lineCount(_ text: String) -> Int {
        text.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
    }

    private static func joined(_ lines: some Sequence<Substring>) -> String {
        lines.map { $0.count > maxLineLength ? $0.prefix(maxLineLength) + "\u{2026}" : $0 }.joined(separator: "\n")
    }
}

extension TextFold {
    /// Lines a reader would see in `hiddenHeight` of rendered text with lines `lineHeight` apart; at least 1 when
    /// anything is hidden. Rendered lines, not source lines: a long paragraph is one source line but many on screen.
    static func estimatedHiddenLines(hiddenHeight: CGFloat, lineHeight: CGFloat) -> Int {
        guard hiddenHeight > 0, lineHeight > 0 else { return 0 }
        return max(1, Int((hiddenHeight / lineHeight).rounded()))
    }
}
