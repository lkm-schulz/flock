import AppKit

/// One piece of a rendered message: flowing text shown by one text view, or a block that stays its own view.
enum MarkdownSegment {
    /// Paragraphs, headings, lists, block quotes and code blocks as one attributed string; colors are roles, see
    /// `MarkdownText`.
    case text(MarkdownTextContent)
    /// Display math, Mermaid diagram or rule.
    case block(MarkdownBlock, MarkdownBlockPlacement)
}

/// Code block inside the flowing text: one paragraph per source line, on a rounded box with a language label that
/// `MarkdownLayoutFragment` draws, and a copy button the text view places over the box.
///
/// Every paragraph of one block carries the same instance as `MarkdownText.codeBlock`.
final class MarkdownCodeBlock: NSObject {
    let language: String?
    /// Source as written, for the copy button.
    let source: String
    /// Leading edge of the box from the leading edge of the text container.
    let inset: CGFloat
    let labelFont: NSFont
    /// Space between the box top and the top of the first code line, holding the language label.
    let headerHeight: CGFloat

    /// Horizontal padding between box edge and code.
    static let padding: CGFloat = 12
    /// Space between the bottom of the last code line and the box bottom.
    static let bottomPadding: CGFloat = 10
    /// Space between the box top and the top of the label.
    static let labelTop: CGFloat = 6
    static let cornerRadius: CGFloat = 8

    init(language: String?, source: String, inset: CGFloat, labelFont: NSFont) {
        self.language = language
        self.source = source
        self.inset = inset
        self.labelFont = labelFont
        headerHeight = Self.labelTop + labelFont.lineHeight + 2
    }
}

/// Colors of code blocks, set on `MarkdownText.codeBlockColors` by the text view.
final class MarkdownCodeBlockColors: NSObject {
    let background: NSColor
    let border: NSColor
    let label: NSColor

    init(background: NSColor, border: NSColor, label: NSColor) {
        self.background = background
        self.border = border
        self.label = label
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MarkdownCodeBlockColors else { return false }
        return background == other.background && border == other.border && label == other.label
    }

    override var hash: Int { background.hashValue }
}

/// Position of a separate block inside lists and block quotes.
struct MarkdownBlockPlacement: Hashable {
    /// Leading inset in points.
    var indent: CGFloat = 0
    /// X positions of quote bars left of the block, outermost first.
    var quoteBars: [CGFloat] = []
    /// Inside a block quote: secondary text color.
    var secondary = false
}

/// Attributes of `MarkdownSegment.text` strings beyond fonts and paragraph styles.
///
/// Strings carry no colors: the text view resolves `role` against the SwiftUI environment, so one cached string serves
/// every color scheme and bubble.
enum MarkdownText {
    /// `Role.rawValue`; text without the attribute has role `primary`.
    static let role = NSAttributedString.Key("HerdrMarkdownRole")
    /// Inline code span, drawn on a rounded background. The value is `true` in built strings; the text view replaces it
    /// with the background `NSColor`.
    static let inlineCode = NSAttributedString.Key("HerdrMarkdownInlineCode")
    /// `[CGFloat]`: x positions of the quote bars beside this paragraph, outermost first.
    static let quoteBars = NSAttributedString.Key("HerdrMarkdownQuoteBars")
    /// `Int`: number of outer quote bars shared with the previous paragraph; those bars run through the spacing above.
    /// Missing: 0, the bars start at the first line.
    static let quoteJoinsPrevious = NSAttributedString.Key("HerdrMarkdownQuoteJoinsPrevious")
    /// `Int`: number of outer quote bars shared with the next paragraph; those bars run to the bottom of the paragraph.
    /// Missing: 0, the bars end at the last line.
    static let quoteJoinsNext = NSAttributedString.Key("HerdrMarkdownQuoteJoinsNext")
    /// `NSColor` of the quote bars, set by the text view.
    static let quoteBarColor = NSAttributedString.Key("HerdrMarkdownQuoteBarColor")

    /// `CodeHighlighter.Kind.rawValue` of a highlighted code token, colored by the text view.
    static let codeToken = NSAttributedString.Key("HerdrMarkdownCodeToken")
    /// `Int` on a diff line: 1 inserted, -1 deleted. The text view adds `lineDecoration`.
    static let diffLine = NSAttributedString.Key("HerdrMarkdownDiffLine")
    /// `MarkdownLineDecoration` of a paragraph, set by the text view: background across the view width and a marker
    /// in the gutter.
    static let lineDecoration = NSAttributedString.Key("HerdrMarkdownLineDecoration")

    /// `MarkdownCodeBlock` of a code line paragraph.
    static let codeBlock = NSAttributedString.Key("HerdrMarkdownCodeBlock")
    /// `Int` bit set on the first (`1`) and last (`2`) paragraph of a code block, where the box has its rounded ends.
    static let codeBlockEdges = NSAttributedString.Key("HerdrMarkdownCodeBlockEdges")
    /// `MarkdownCodeBlockColors` of a code line paragraph, set by the text view.
    static let codeBlockColors = NSAttributedString.Key("HerdrMarkdownCodeBlockColors")

    /// `MarkdownSourceLine` of a paragraph: Markdown block structure, for copying a selection as Markdown.
    static let source = NSAttributedString.Key("HerdrMarkdownSource")
    /// `true` on the list marker characters at the start of a list item paragraph; copying writes the Markdown marker
    /// of `source` in place of these characters.
    static let listMarker = NSAttributedString.Key("HerdrMarkdownListMarker")
    /// `InlinePresentationIntent.rawValue` of inline text (emphasis, strong, strikethrough, code), for copying.
    static let inlineIntent = NSAttributedString.Key("HerdrMarkdownInlineIntent")

    /// Line break inside a paragraph (U+2028).
    static let lineSeparator = "\u{2028}"

    enum Role: Int {
        case primary, secondary
    }

    /// Bar width and the gap between bar and quoted text.
    static let quoteBarWidth: CGFloat = 3
    static let quoteInset: CGFloat = 13
    /// Horizontal padding of inline code backgrounds; reserved as kerning so neighbours never overlap the background.
    static let inlineCodePadding: CGFloat = 3
    /// Kerning before and after an inline code span: the padding plus a gap to the neighbouring characters.
    static let inlineCodeKern: CGFloat = 3.5
    /// Rendering attribute (`NSColor`) of the hovered link: TextKit 2 draws no underline from rendering attributes, so
    /// `MarkdownLayoutFragment` draws this one.
    static let hoverUnderline = NSAttributedString.Key("HerdrMarkdownHoverUnderline")
}

/// Builds `MarkdownSegment`s from a parsed document.
///
/// Flowing blocks are laid out with paragraph styles: list markers as tab-aligned text, nested content as head indents,
/// block quotes as indents plus `MarkdownText.quoteBars`, code blocks as indented paragraphs plus
/// `MarkdownText.codeBlock`, tables as a paragraph holding one `MarkdownTableAttachment`. Spacing mirrors a `VStack`: `blockSpacing` between structural blocks, a smaller gap
/// between paragraphs and between list items.
@MainActor
struct MarkdownSegmentBuilder {
    let style: MarkdownStyle
    let inlineMath: [String]
    private let fonts: MarkdownFonts

    private var segments: [MarkdownSegment] = []
    private var text = NSMutableAttributedString()
    private var gap: Gap?
    private var previousQuoteBars: [CGFloat] = []
    private var previousParagraph: NSRange?
    /// Space above the text: the header of a code block starting the text, since TextKit ignores spacing before the
    /// first paragraph.
    private var topInset: CGFloat = 0
    /// The text ends with a code block, whose bottom padding TextKit leaves out of the text height.
    private var endsWithCode = false
    /// The text has code blocks or tables, which span the whole width.
    private var fillsWidth = false

    private enum Gap: Int, Comparable {
        case item, paragraph, block
        static func < (lhs: Gap, rhs: Gap) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct Context {
        var indent: CGFloat = 0
        var quoteBars: [CGFloat] = []
        var secondary = false
        var listDepth = 0
        /// Markdown prefix of each line of content at this level: quote markers and list item indentation.
        var sourcePrefix = ""
        /// List marker for the next paragraph, consumed by it. `source`: Markdown prefix of the first line of the
        /// item, the marker included (`"> - "`).
        var marker: (text: String, width: CGFloat, source: String)?
    }

    init(style: MarkdownStyle, inlineMath: [String]) {
        self.style = style
        self.inlineMath = inlineMath
        fonts = MarkdownFonts(style: style)
    }

    static func segments(_ document: MarkdownDocument, style: MarkdownStyle) -> [MarkdownSegment] {
        var builder = MarkdownSegmentBuilder(style: style, inlineMath: document.inlineMath)
        builder.append(document.blocks, Context())
        builder.flush()
        return builder.segments
    }

    /// A code block alone as flowing text, for a separate block that failed to render (a Mermaid diagram with an error).
    static func codeText(language: String, source: String, style: MarkdownStyle) -> MarkdownTextContent? {
        var builder = MarkdownSegmentBuilder(style: style, inlineMath: [])
        builder.codeBlock(language: language, source: source, Context())
        builder.flush()
        guard case let .text(content)? = builder.segments.first else { return nil }
        return content
    }

    /// Spacing between segments and between structural blocks.
    static func blockSpacing(_ style: MarkdownStyle) -> CGFloat { style.fontSize * 0.75 }

    private mutating func append(_ blocks: [MarkdownBlock], _ context: Context) {
        var context = context
        for block in blocks {
            switch block {
            case let .paragraph(inline):
                paragraph(styled(inline, scale: 1, weight: .regular), context)
            case let .heading(level, inline):
                paragraph(styled(inline, scale: Self.headingScale(level), weight: .semibold), context, headingLevel: level)
            case let .quote(inner):
                request(.block)
                var quoted = context
                quoted.quoteBars.append(context.indent)
                quoted.indent += MarkdownText.quoteInset
                quoted.secondary = true
                quoted.sourcePrefix += "> "
                // An item starting with a quote: the quote marker follows the list marker.
                quoted.marker?.source += "> "
                append(inner, quoted)
                // A marker the quote did not consume (empty quote) must not move to the next block.
                quoted.marker = nil
                request(.block)
            case let .list(ordered, items):
                // A list nested in an item continues the outer list: item spacing above and below, as between items.
                let around: Gap = context.listDepth > 0 ? .item : .block
                request(around)
                list(ordered: ordered, items: items, context)
                request(around)
            case let .table(alignments, header, rows):
                table(alignments: alignments, header: header, rows: rows, context)
            case let .code(language, source) where language != "math" && language != "mermaid":
                codeBlock(language: language, source: source, context)
            case .code, .rule:
                placeSeparately(context)
                segments.append(.block(block, placement(context)))
            }
            context.marker = nil
        }
    }

    private func placement(_ context: Context) -> MarkdownBlockPlacement {
        MarkdownBlockPlacement(indent: context.indent, quoteBars: context.quoteBars, secondary: context.secondary)
    }

    /// Ends the current text segment before a block shown as its own view.
    private mutating func placeSeparately(_ context: Context) {
        // An item starting with a separate block shows its marker on a line of its own.
        if context.marker != nil { paragraph(NSAttributedString(), context) }
        flush()
    }

    /// Table as a paragraph of its own holding one attachment character, a block spacing from its neighbours.
    private mutating func table(
        alignments: [MarkdownBlock.ColumnAlignment], header: [AttributedString], rows: [[AttributedString]], _ context: Context
    ) {
        // An item starting with a table shows its marker on a line of its own.
        if context.marker != nil { paragraph(NSAttributedString(), context) }
        let table = MarkdownTable(
            alignments: alignments, header: header.map { cell($0, weight: .semibold) },
            rows: rows.map { $0.map { cell($0, weight: .regular) } },
            source: MarkdownTableText(alignments: alignments, header: header, rows: rows, inlineMath: inlineMath)
        )
        let font = fonts.body(scale: 1, weight: .regular, italic: false)
        let attachment = MarkdownTableAttachment(table: table, secondary: context.secondary, font: font)
        request(.block)
        var unmarked = context
        unmarked.marker = nil
        paragraph(NSAttributedString(string: "\u{FFFC}", attributes: [.attachment: attachment, .font: font]), unmarked)
        request(.block)
        fillsWidth = true
    }

    /// Table cell text; the cell view aligns the text, which hugs its lines.
    private func cell(_ inline: AttributedString, weight: NSFont.Weight) -> MarkdownTextContent {
        let text = NSMutableAttributedString(attributedString: styled(inline, scale: 1, weight: weight))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return MarkdownTextContent(text)
    }

    private mutating func list(ordered: Bool, items: [MarkdownBlock.ListItem], _ context: Context) {
        let markerWidth = CGFloat(style.fontSize * (ordered ? 1.3 : 0.8))
        let spacing = style.fontSize * 0.45
        for (index, item) in items.enumerated() {
            // Items are an item gap apart even when the previous one ends in a nested list or quote.
            if index > 0 { gap = .item }
            var nested = context
            nested.listDepth += 1
            let source = ordered ? "\(item.ordinal). " : "- "
            // A list starting an item continues the first line of the outer item (`- - a`).
            nested.marker = (
                ordered ? "\(item.ordinal)." : ["•", "◦", "▪︎"][context.listDepth % 3], markerWidth,
                ((index == 0 ? context.marker?.source : nil) ?? context.sourcePrefix) + source
            )
            nested.sourcePrefix = context.sourcePrefix + String(repeating: " ", count: source.count)
            nested.indent = context.indent + markerWidth + spacing
            append(item.blocks, nested)
        }
    }

    private mutating func request(_ gap: Gap) {
        self.gap = max(self.gap ?? gap, gap)
    }

    private mutating func paragraph(_ inline: NSAttributedString, _ context: Context, headingLevel: Int = 0) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.headIndent = context.indent
        paragraph.firstLineHeadIndent = context.indent
        let heading = headingLevel > 0 ? String(repeating: "#", count: headingLevel) + " " : ""
        let source = MarkdownSourceLine(
            first: (context.marker?.source ?? context.sourcePrefix) + heading, rest: context.sourcePrefix,
            blankLineBefore: (gap ?? .paragraph) != .item
        )
        if text.length > 0 {
            let spacing = switch gap ?? .paragraph {
            case .item: style.fontSize * 0.35
            // A blank line of 0.55 times the body size, as between paragraphs of SwiftUI prose.
            case .paragraph: (fonts.body(scale: 0.55, weight: .regular, italic: false).lineHeight + style.lineSpacing).rounded()
            case .block: Self.blockSpacing(style)
            }
            // TextKit already puts the line spacing of the last line between the paragraphs.
            paragraph.paragraphSpacingBefore = max(0, spacing - style.lineSpacing)
            text.append(NSAttributedString(string: "\n"))
        }
        gap = nil
        let line = NSMutableAttributedString()
        if let marker = context.marker {
            // Marker right-aligned in its column, content at the head indent: "\t•\tcontent".
            let markerStart = context.indent - marker.width - style.fontSize * 0.45
            paragraph.firstLineHeadIndent = markerStart
            paragraph.tabStops = [
                NSTextTab(textAlignment: .right, location: markerStart + marker.width),
                NSTextTab(textAlignment: .left, location: context.indent),
            ]
            line.append(NSAttributedString(string: "\t\(marker.text)\t", attributes: [
                .font: fonts.marker, MarkdownText.role: MarkdownText.Role.secondary.rawValue, MarkdownText.listMarker: true,
            ]))
        }
        line.append(inline)
        line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
        line.addAttribute(MarkdownText.source, value: source, range: NSRange(location: 0, length: line.length))
        appendParagraphs(line, lastParagraph: NSRange(location: 0, length: line.length), context)
        endsWithCode = false
    }

    /// Code block as paragraphs of the text, one per source line, inset by the box padding.
    private mutating func codeBlock(language: String?, source: String, _ context: Context) {
        // An item starting with a code block shows its marker on a line of its own.
        if context.marker != nil { paragraph(NSAttributedString(), context) }
        let block = MarkdownCodeBlock(
            language: language, source: source, inset: context.indent, labelFont: fonts.label
        )
        let lineSpacing = style.lineSpacing * 0.5
        // Trailing empty lines would leave an empty paragraph without attributes at the end of the text.
        var shown = Substring(source)
        while shown.hasSuffix("\n") { shown.removeLast() }
        let code = CodeText.code(
            shown.isEmpty ? " " : String(shown), language: language, font: fonts.code(scale: 1, italic: false),
            lineSpacing: lineSpacing, leading: context.indent + MarkdownCodeBlock.padding, trailing: MarkdownCodeBlock.padding
        )
        let characters = code.string as NSString
        let first = characters.paragraphRange(for: NSRange(location: 0, length: 0))
        let last = characters.paragraphRange(for: NSRange(location: characters.length - 1, length: 0))
        var spacingBefore: CGFloat = 0
        if text.length > 0 {
            // The box starts a block spacing below the previous paragraph; TextKit puts the line spacing of a paragraph
            // above its first line.
            spacingBefore = Self.blockSpacing(style) - lineSpacing + block.headerHeight
            text.append(NSAttributedString(string: "\n"))
        } else {
            topInset = block.headerHeight
        }
        Self.adjustStyle(of: code, in: first) { $0.paragraphSpacingBefore = spacingBefore }
        Self.adjustStyle(of: code, in: last) { $0.paragraphSpacing = MarkdownCodeBlock.bottomPadding }
        let whole = NSRange(location: 0, length: code.length)
        code.addAttribute(MarkdownText.codeBlock, value: block, range: whole)
        let source = MarkdownSourceLine(first: context.sourcePrefix, rest: context.sourcePrefix, blankLineBefore: true)
        code.addAttribute(MarkdownText.source, value: source, range: whole)
        code.addAttribute(MarkdownText.codeBlockEdges, value: first == last ? 3 : 1, range: first)
        if first != last { code.addAttribute(MarkdownText.codeBlockEdges, value: 2, range: last) }
        if !context.quoteBars.isEmpty {
            // Bars run through all lines of the block; the ends join their neighbours as for other paragraphs.
            code.addAttribute(MarkdownText.quoteJoinsPrevious, value: context.quoteBars.count, range: whole)
            code.addAttribute(MarkdownText.quoteJoinsNext, value: context.quoteBars.count, range: whole)
            code.removeAttribute(MarkdownText.quoteJoinsPrevious, range: first)
            code.removeAttribute(MarkdownText.quoteJoinsNext, range: last)
        }
        appendParagraphs(code, lastParagraph: last, context)
        gap = .block
        endsWithCode = true
        fillsWidth = true
    }

    private static func adjustStyle(
        of string: NSMutableAttributedString, in range: NSRange, _ change: (NSMutableParagraphStyle) -> Void
    ) {
        let current = string.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        let style = (current?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        change(style)
        string.addAttribute(.paragraphStyle, value: style, range: range)
    }

    /// Appends paragraphs with paragraph styles, adding quote bars, quote joins with the previous paragraph and the
    /// secondary role. `lastParagraph` is the range of the last paragraph in `line`.
    private mutating func appendParagraphs(_ line: NSMutableAttributedString, lastParagraph: NSRange, _ context: Context) {
        let whole = NSRange(location: 0, length: line.length)
        let shared = zip(previousQuoteBars, context.quoteBars).prefix { $0 == $1 }.count
        if shared > 0, let previousParagraph {
            text.addAttribute(MarkdownText.quoteJoinsNext, value: shared, range: previousParagraph)
            let first = (line.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            line.addAttribute(MarkdownText.quoteJoinsPrevious, value: shared, range: first)
        }
        if !context.quoteBars.isEmpty {
            line.addAttribute(MarkdownText.quoteBars, value: context.quoteBars, range: whole)
        }
        previousQuoteBars = context.quoteBars
        if context.secondary {
            line.addAttribute(MarkdownText.role, value: MarkdownText.Role.secondary.rawValue, range: whole)
        }
        previousParagraph = NSRange(location: text.length + lastParagraph.location, length: lastParagraph.length)
        text.append(line)
    }

    private mutating func flush() {
        guard text.length > 0 else { return }
        segments.append(.text(MarkdownTextContent(
            text, topInset: topInset, bottomInset: endsWithCode ? MarkdownCodeBlock.bottomPadding : 0, fillsWidth: fillsWidth
        )))
        text = NSMutableAttributedString()
        gap = nil
        previousQuoteBars = []
        previousParagraph = nil
        topInset = 0
        endsWithCode = false
        fillsWidth = false
    }

    static func headingScale(_ level: Int) -> Double {
        switch level {
        case 1: 1.45
        case 2: 1.25
        case 3: 1.1
        default: 1
        }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Inline Markdown with fonts, links, strikethrough, inline code and math attachments.
    func styled(_ inline: AttributedString, scale: Double, weight: NSFont.Weight) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previousCode = false
        for run in inline.runs {
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let italic = intent.contains(.emphasized)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: isCode
                    ? fonts.code(scale: scale, italic: italic)
                    : fonts.body(scale: scale, weight: intent.contains(.stronglyEmphasized) ? .semibold : weight, italic: italic),
            ]
            let link = run.link ?? run.imageURL
            if let link { attributes[.link] = link }
            if !intent.isEmpty { attributes[MarkdownText.inlineIntent] = intent.rawValue }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // Line breaks inside a paragraph are line separators: "\n" would start a paragraph with its spacing.
            let string = String(inline[run.range].characters).replacingOccurrences(of: "\n", with: MarkdownText.lineSeparator)
            if isCode {
                attributes[MarkdownText.inlineCode] = true
                // Room for the background padding: kerning after the preceding character and after the last code character.
                if !previousCode, result.length > 0 {
                    let last = NSRange(location: result.length - 1, length: 1)
                    if result.attributedSubstring(from: last).string != MarkdownText.lineSeparator {
                        result.addAttribute(.kern, value: MarkdownText.inlineCodeKern, range: last)
                    }
                }
                let piece = NSMutableAttributedString(string: string, attributes: attributes)
                if piece.length > 0 {
                    piece.addAttribute(.kern, value: MarkdownText.inlineCodeKern, range: NSRange(location: piece.length - 1, length: 1))
                }
                result.append(piece)
            } else {
                let piece: NSAttributedString
                if !inlineMath.isEmpty, string.contains(MarkdownPreprocessor.placeholderStart) {
                    piece = withMath(string, attributes: attributes, fontSize: style.fontSize * scale)
                } else {
                    piece = NSAttributedString(string: string, attributes: attributes)
                }
                let start = result.length
                result.append(piece)
                if link == nil { Self.linkFiles(in: piece, at: start, result: result) }
            }
            previousCode = isCode
        }
        return result
    }

    // Foundation autolinks web addresses but leaves bare file URLs as text.
    private static func linkFiles(in piece: NSAttributedString, at start: Int, result: NSMutableAttributedString) {
        guard piece.string.range(of: "file://", options: .caseInsensitive) != nil else { return }
        let range = NSRange(location: 0, length: piece.length)
        for match in linkDetector?.matches(in: piece.string, range: range) ?? [] {
            guard let url = match.url, url.isFileURL else { continue }
            let span = NSRange(location: start + match.range.location, length: match.range.length)
            result.addAttribute(.link, value: url, range: span)
        }
    }

    /// Replaces math placeholders with `MathAttachment`s.
    private func withMath(_ string: String, attributes: [NSAttributedString.Key: Any], fontSize: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var rest = Substring(string)
        while let start = rest.firstIndex(of: MarkdownPreprocessor.placeholderStart),
              let end = rest[start...].firstIndex(of: MarkdownPreprocessor.placeholderEnd) {
            result.append(NSAttributedString(string: String(rest[..<start]), attributes: attributes))
            if let index = Int(rest[rest.index(after: start) ..< end]), inlineMath.indices.contains(index) {
                let attachment = MathAttachment(latex: inlineMath[index], rendered: MathImages.render(inlineMath[index], fontSize: fontSize, display: false))
                var mathAttributes = attributes
                mathAttributes[.attachment] = attachment
                result.append(NSAttributedString(string: "\u{FFFC}", attributes: mathAttributes))
            }
            rest = rest[rest.index(after: end)...]
        }
        result.append(NSAttributedString(string: String(rest), attributes: attributes))
        return result
    }
}

/// Inline LaTeX as a text attachment. Built strings carry the untinted template image; the text view replaces each
/// attachment with `tinted(_:)` for its text color, since AppKit text does not tint template images.
final class MathAttachment: NSTextAttachment {
    let latex: String
    let rendered: MathImages.Rendered

    @MainActor
    init(latex: String, rendered: MathImages.Rendered, color: NSColor? = nil) {
        self.latex = latex
        self.rendered = rendered
        super.init(data: nil, ofType: nil)
        image = color.map { MathImages.tinted(rendered.image, color: $0) } ?? rendered.image
        bounds = CGRect(x: 0, y: -rendered.descent, width: rendered.image.size.width, height: rendered.image.size.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not coded") }

    @MainActor
    func tinted(_ color: NSColor) -> MathAttachment {
        MathAttachment(latex: latex, rendered: rendered, color: color)
    }
}

/// AppKit fonts for a `MarkdownStyle`, matching the SwiftUI fonts of `MarkdownStyle.body` and `code`.
@MainActor
struct MarkdownFonts {
    let style: MarkdownStyle

    private struct Key: Hashable {
        var family: String?
        var size: CGFloat
        var weight: CGFloat
        var italic: Bool
        var code: Bool
    }

    private static var cache: [Key: NSFont] = [:]

    func body(scale: Double, weight: NSFont.Weight, italic: Bool) -> NSFont {
        font(Key(family: style.fontFamily, size: style.fontSize * scale, weight: weight.rawValue, italic: italic, code: false))
    }

    func code(scale: Double, italic: Bool) -> NSFont {
        font(Key(family: style.codeFamily, size: style.codeFontSize * scale, weight: NSFont.Weight.regular.rawValue, italic: italic, code: true))
    }

    /// Language label of code blocks.
    var label: NSFont {
        .systemFont(ofSize: max(10, style.fontSize - 3))
    }

    /// List markers: body font with monospaced digits, so numbers align.
    var marker: NSFont {
        let body = body(scale: 1, weight: .regular, italic: false)
        let descriptor = body.fontDescriptor.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
        ]]])
        return NSFont(descriptor: descriptor, size: body.pointSize) ?? body
    }

    private func font(_ key: Key) -> NSFont {
        if let font = Self.cache[key] { return font }
        let weight = NSFont.Weight(key.weight)
        var font: NSFont
        if let family = key.family {
            let descriptor = NSFontDescriptor(fontAttributes: [
                .family: family, .traits: [NSFontDescriptor.TraitKey.weight: key.weight],
            ])
            font = NSFont(descriptor: descriptor, size: key.size) ?? NSFont(name: family, size: key.size)
                ?? (key.code ? .monospacedSystemFont(ofSize: key.size, weight: weight) : .systemFont(ofSize: key.size, weight: weight))
        } else {
            font = key.code ? .monospacedSystemFont(ofSize: key.size, weight: weight) : .systemFont(ofSize: key.size, weight: weight)
        }
        if key.italic {
            let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
            font = NSFont(descriptor: descriptor, size: key.size) ?? font
        }
        Self.cache[key] = font
        return font
    }
}

extension NSFont {
    /// Default line height of the font as TextKit lays it out.
    var lineHeight: CGFloat { ceil(ascender - descender + leading) }
}
