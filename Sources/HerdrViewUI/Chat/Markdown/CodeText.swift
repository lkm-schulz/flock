import AppKit

/// Code blocks and edit diffs as text for `MarkdownNSTextView`: one paragraph per source line, soft-wrapped at the
/// view width instead of scrolling horizontally.
///
/// A wrapped line continues at the indentation of its leading whitespace (hanging indent), so a continuation never
/// reads as a new statement. The strings hold the source lines unchanged, without inserted breaks or markers, so a
/// selection copies the original text.
@MainActor
enum CodeText {
    /// Columns per tab.
    static let tabColumns = 4
    /// Hanging indents stop at this many columns, so deeply indented lines keep room to wrap in narrow views.
    static let maximumHangingColumns = 24
    /// Width of the diff marker column (`+`, `−`) before each line.
    static let diffGutter: CGFloat = 18
    /// Space after the end of the longest wrapped diff line, inside the line background.
    static let diffTrailingInset: CGFloat = 10

    /// Highlighted code, inset by `leading` and `trailing` points. Token colors are `MarkdownText.codeToken` kinds; the
    /// text view resolves them per color scheme.
    static func code(
        _ source: String, language: String?, font: NSFont, lineSpacing: CGFloat, leading: CGFloat = 0, trailing: CGFloat = 0
    ) -> NSMutableAttributedString {
        let text = NSMutableAttributedString(string: source, attributes: [.font: font])
        let indents = HangingIndents(font: font, gutter: leading, trailingInset: trailing)
        (source as NSString).enumerateSubstrings(
            in: NSRange(location: 0, length: text.length), options: [.byParagraphs, .substringNotRequired]
        ) { _, range, enclosing, _ in
            let line = (source as NSString).substring(with: range)
            text.addAttribute(.paragraphStyle, value: indents.style(for: line, lineSpacing: lineSpacing), range: enclosing)
        }
        for token in CodeHighlighter.tokens(source, language: language) where NSMaxRange(token.range) <= text.length {
            text.addAttribute(MarkdownText.codeToken, value: token.kind.rawValue, range: token.range)
        }
        return text
    }

    /// Diff lines in a marker gutter; `MarkdownText.diffLine` marks inserted and deleted lines, whose background and
    /// marker the text view draws across every wrapped line.
    static func diff(_ lines: [DiffLine], font: NSFont) -> MarkdownTextContent {
        let key = DiffKey(lines: lines, font: font)
        if let cached = diffs[key] { return cached }
        let text = NSMutableAttributedString()
        let indents = HangingIndents(font: font, gutter: diffGutter, trailingInset: diffTrailingInset)
        for (index, line) in lines.enumerated() {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .paragraphStyle: indents.style(for: line.text, lineSpacing: 0),
            ]
            if line.kind != .context { attributes[MarkdownText.diffLine] = line.kind == .inserted ? 1 : -1 }
            // The newline belongs to the paragraph it ends, so it carries that paragraph's attributes.
            text.append(NSAttributedString(string: index < lines.count - 1 ? line.text + "\n" : line.text, attributes: attributes))
        }
        let content = MarkdownTextContent(text)
        // Bounded; transcripts rebuild only rows that scroll in.
        if diffs.count > 500 { diffs.removeAll() }
        diffs[key] = content
        return content
    }

    private struct DiffKey: Hashable {
        var lines: [DiffLine]
        var font: NSFont
    }

    private static var diffs: [DiffKey: MarkdownTextContent] = [:]

    /// Columns of leading whitespace, with tabs advancing to the next tab stop.
    static func indentColumns(_ line: String) -> Int {
        var columns = 0
        for character in line {
            switch character {
            case " ": columns += 1
            case "\t": columns += tabColumns - columns % tabColumns
            default: return columns
            }
        }
        return columns
    }

    /// Paragraph styles by indentation, shared between lines of one string.
    @MainActor
    private final class HangingIndents {
        let space: CGFloat
        let gutter: CGFloat
        let trailingInset: CGFloat
        private var styles: [Int: NSParagraphStyle] = [:]

        init(font: NSFont, gutter: CGFloat = 0, trailingInset: CGFloat = 0) {
            space = (" " as NSString).size(withAttributes: [.font: font]).width
            self.gutter = gutter
            self.trailingInset = trailingInset
        }

        func style(for line: String, lineSpacing: CGFloat) -> NSParagraphStyle {
            let columns = min(CodeText.indentColumns(line), CodeText.maximumHangingColumns)
            if let style = styles[columns] { return style }
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineSpacing
            style.firstLineHeadIndent = gutter
            style.headIndent = gutter + CGFloat(columns) * space
            style.tailIndent = -trailingInset
            style.tabStops = []
            style.defaultTabInterval = CGFloat(CodeText.tabColumns) * space
            style.lineBreakMode = .byWordWrapping
            styles[columns] = style
            return style
        }
    }
}
