import AppKit
@testable import HerdrViewUI
import Testing

@MainActor
struct MarkdownSegmentTests {
    private let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)

    private func segments(_ markdown: String) -> [MarkdownSegment] {
        MarkdownSegmentBuilder.segments(MarkdownDocument(markdown: markdown), style: style)
    }

    private func text(_ markdown: String) throws -> NSAttributedString {
        let all = segments(markdown)
        try #require(all.count == 1)
        guard case let .text(content) = all[0] else {
            Issue.record("expected one text segment")
            return NSAttributedString()
        }
        return content.string
    }

    private func paragraphStyle(_ string: NSAttributedString, of substring: String) throws -> NSParagraphStyle {
        let range = (string.string as NSString).range(of: substring)
        try #require(range.location != NSNotFound)
        return try #require(string.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)
    }

    @Test func transcriptLinkDestinations() throws {
        let rendered = try text("""
        See file:///tmp/my%20notes.txt and https://example.org.
        [Open the interactive concepts](./notes/concepts.html)
        [notes](/tmp/my%20notes.txt#L4) [file](file:///tmp/a.txt) [https://example.org](https://example.net)
        `file:///tmp/code`
        ![Dark mode](/tmp/row44-true.png)
        ![Light mode](/tmp/row44-false.png)
        [![Preview](/tmp/thumb.png)](/tmp/full.png)
        """)
        let directory = URL(filePath: "/tmp/my project", directoryHint: .isDirectory)
        var links: [String] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL {
                links.append((MarkdownNSTextView.fileDestination(url, relativeTo: directory) ?? url).absoluteString)
            }
        }
        #expect(links == [
            "file:///tmp/my%20notes.txt", "https://example.org",
            "file:///tmp/my%20project/notes/concepts.html", "file:///tmp/my%20notes.txt#L4",
            "file:///tmp/a.txt", "https://example.net",
            "file:///tmp/row44-true.png", "file:///tmp/row44-false.png", "file:///tmp/full.png",
        ])
    }

    @Test func relativeFileDestinations() throws {
        let directory = URL(filePath: "/tmp/project", directoryHint: .isDirectory)
        let path = try #require(URL(string: "../my%20notes.html#section"))
        #expect(MarkdownNSTextView.fileDestination(path) == nil)
        #expect(MarkdownNSTextView.fileDestination(path, relativeTo: directory)?.absoluteString
            == "file:///tmp/my%20notes.html#section")
        for value in ["//example.org/file", "#section", "?query", "mailto:user@example.org"] {
            let url = try #require(URL(string: value))
            #expect(MarkdownNSTextView.fileDestination(url, relativeTo: directory) == nil)
        }
    }

    @Test func flowingBlocksShareOneTextSegment() {
        let all = segments("# Title\n\nFirst.\n\n- one\n- two\n\n> quoted")
        #expect(all.count == 1)
    }

    @Test func separateBlocksSplitTheText() {
        let all = segments("Before.\n\n$$\nx^2\n$$\n\nAfter.")
        let kinds = all.map { segment -> String in
            switch segment {
            case .text: "text"
            case .block: "block"
            }
        }
        #expect(kinds == ["text", "block", "text"])
    }

    @Test func tableJoinsTheTextAsAttachmentParagraph() throws {
        let all = segments("Before.\n\n| a | b |\n|---|--:|\n| 1 | 2 |\n\nAfter.")
        try #require(all.count == 1)
        guard case let .text(content) = all[0] else { Issue.record("expected one text segment"); return }
        #expect(content.string.string == "Before.\n\u{FFFC}\nAfter.")
        #expect(content.fillsWidth)
        let location = (content.string.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(content.string.attribute(.attachment, at: location, effectiveRange: nil) as? MarkdownTableAttachment)
        #expect(attachment.table.alignments == [.leading, .trailing])
        #expect(attachment.table.header.map(\.string.string) == ["a", "b"])
        #expect(attachment.table.rows.map { $0.map(\.string.string) } == [["1", "2"]])
        let spacing = MarkdownSegmentBuilder.blockSpacing(style) - style.lineSpacing
        #expect(try paragraphStyle(content.string, of: "\u{FFFC}").paragraphSpacingBefore == spacing)
        #expect(try paragraphStyle(content.string, of: "After.").paragraphSpacingBefore == spacing)
    }

    @Test func tableInListItemPutsMarkerOnOwnLine() throws {
        let string = try text("- | a |\n  |---|\n  | 1 |")
        #expect(string.string == "\t•\t\n\u{FFFC}")
        #expect(try paragraphStyle(string, of: "\u{FFFC}").headIndent > 0)
    }

    @Test func codeBlockJoinsTheTextAsIndentedParagraphs() throws {
        let all = segments("Before.\n\n```swift\nlet x = 1\n    let y = 2\n```\n\nAfter.")
        try #require(all.count == 1)
        guard case let .text(content) = all[0] else { Issue.record("expected one text segment"); return }
        let string = content.string
        #expect(string.string == "Before.\nlet x = 1\n    let y = 2\nAfter.")
        #expect(content.fillsWidth)
        #expect(content.topInset == 0 && content.bottomInset == 0)
        let first = (string.string as NSString).range(of: "let x")
        let last = (string.string as NSString).range(of: "let y")
        let block = try #require(string.attribute(MarkdownText.codeBlock, at: first.location, effectiveRange: nil) as? MarkdownCodeBlock)
        #expect(block.source == "let x = 1\n    let y = 2")
        #expect(block.language == "swift")
        #expect(string.attribute(MarkdownText.codeBlock, at: last.location, effectiveRange: nil) as? MarkdownCodeBlock === block)
        #expect(string.attribute(MarkdownText.codeBlock, at: 0, effectiveRange: nil) == nil)
        #expect(string.attribute(MarkdownText.codeBlockEdges, at: first.location, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.codeBlockEdges, at: last.location, effectiveRange: nil) as? Int == 2)
        let firstStyle = try paragraphStyle(string, of: "let x")
        #expect(firstStyle.firstLineHeadIndent == MarkdownCodeBlock.padding)
        #expect(firstStyle.tailIndent == -MarkdownCodeBlock.padding)
        let before = MarkdownSegmentBuilder.blockSpacing(style) - style.lineSpacing * 0.5 + block.headerHeight
        #expect(abs(firstStyle.paragraphSpacingBefore - before) < 0.001)
        let lastStyle = try paragraphStyle(string, of: "let y")
        #expect(lastStyle.paragraphSpacing == MarkdownCodeBlock.bottomPadding)
        #expect(lastStyle.headIndent > lastStyle.firstLineHeadIndent)
        #expect(try paragraphStyle(string, of: "After.").paragraphSpacingBefore == MarkdownSegmentBuilder.blockSpacing(style) - style.lineSpacing)
    }

    @Test func codeBlockAtTheEdgesInsetsTheText() throws {
        let all = segments("```\nmake\n```")
        try #require(all.count == 1)
        guard case let .text(content) = all[0] else { Issue.record("expected one text segment"); return }
        let block = try #require(content.string.attribute(MarkdownText.codeBlock, at: 0, effectiveRange: nil) as? MarkdownCodeBlock)
        #expect(content.string.string == "make")
        #expect(content.topInset == block.headerHeight)
        #expect(content.bottomInset == MarkdownCodeBlock.bottomPadding)
        #expect(content.string.attribute(MarkdownText.codeBlockEdges, at: 0, effectiveRange: nil) as? Int == 3)
    }

    @Test func codeBlockInQuoteJoinsTheQuoteBars() throws {
        let string = try text("> quoted\n>\n> ```\n> a\n> b\n> ```")
        let a = (string.string as NSString).range(of: "a").location
        let b = (string.string as NSString).range(of: "b").location
        #expect(string.attribute(MarkdownText.quoteBars, at: b, effectiveRange: nil) as? [CGFloat] == [0])
        #expect(string.attribute(MarkdownText.quoteJoinsPrevious, at: a, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.quoteJoinsNext, at: a, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.quoteJoinsPrevious, at: b, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.quoteJoinsNext, at: b, effectiveRange: nil) == nil)
    }

    @Test func listMarkersAreTabAlignedSecondaryText() throws {
        let string = try text("1. first\n2. second")
        #expect(string.string == "\t1.\tfirst\n\t2.\tsecond")
        let marker = (string.string as NSString).range(of: "1.")
        let role = string.attribute(MarkdownText.role, at: marker.location, effectiveRange: nil) as? Int
        #expect(role == MarkdownText.Role.secondary.rawValue)
        let style = try paragraphStyle(string, of: "first")
        #expect(style.tabStops.count == 2)
        #expect(style.headIndent == style.tabStops[1].location)
    }

    @Test func hardBreakIsLineSeparatorNotParagraph() throws {
        let string = try text("one  \ntwo")
        #expect(string.string == "one\(MarkdownText.lineSeparator)two")
    }

    @Test func inlineCodeCarriesAttributeAndKerning() throws {
        let string = try text("call `f()` now")
        let ns = string.string as NSString
        let code = ns.range(of: "f()")
        #expect(string.attribute(MarkdownText.inlineCode, at: code.location, effectiveRange: nil) as? Bool == true)
        #expect(string.attribute(MarkdownText.inlineCode, at: 0, effectiveRange: nil) == nil)
        let before = string.attribute(.kern, at: code.location - 1, effectiveRange: nil) as? CGFloat
        let last = string.attribute(.kern, at: NSMaxRange(code) - 1, effectiveRange: nil) as? CGFloat
        #expect(before == MarkdownText.inlineCodeKern)
        #expect(last == MarkdownText.inlineCodeKern)
    }

    @Test func quoteParagraphsJoinTheirBars() throws {
        let string = try text("> first\n>\n> second\n\nafter")
        let ns = string.string as NSString
        let first = ns.range(of: "first").location
        let second = ns.range(of: "second").location
        let after = ns.range(of: "after").location
        #expect(string.attribute(MarkdownText.quoteBars, at: first, effectiveRange: nil) as? [CGFloat] == [0])
        #expect(string.attribute(MarkdownText.quoteJoinsNext, at: first, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.quoteJoinsPrevious, at: first, effectiveRange: nil) == nil)
        #expect(string.attribute(MarkdownText.quoteJoinsPrevious, at: second, effectiveRange: nil) as? Int == 1)
        #expect(string.attribute(MarkdownText.quoteJoinsNext, at: second, effectiveRange: nil) == nil)
        #expect(string.attribute(MarkdownText.quoteBars, at: after, effectiveRange: nil) == nil)
        #expect(string.attribute(MarkdownText.role, at: first, effectiveRange: nil) as? Int == MarkdownText.Role.secondary.rawValue)
    }

    @Test func listItemsAreCloserThanParagraphs() throws {
        let string = try text("Intro.\n\nNext.\n\n- one\n- two")
        let paragraph = try paragraphStyle(string, of: "Next.").paragraphSpacingBefore
        let item = try paragraphStyle(string, of: "two").paragraphSpacingBefore
        let block = try paragraphStyle(string, of: "one").paragraphSpacingBefore
        #expect(item < paragraph)
        #expect(item < block)
        // Line spacing already sits between paragraphs, so the paragraph spacing excludes it.
        #expect(abs(block - (MarkdownSegmentBuilder.blockSpacing(style) - style.lineSpacing)) < 0.001)
    }

    @Test func nestedListsUseItemSpacingOnBothEnds() throws {
        let string = try text("1. one\n   - a\n   - b\n2. two")
        let item = try paragraphStyle(string, of: "b").paragraphSpacingBefore
        #expect(try paragraphStyle(string, of: "a").paragraphSpacingBefore == item)
        #expect(try paragraphStyle(string, of: "two").paragraphSpacingBefore == item)
    }
}

@MainActor
struct CodeTextTests {
    private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var space: CGFloat { (" " as NSString).size(withAttributes: [.font: font]).width }

    private func style(_ string: NSAttributedString, line: Int) throws -> NSParagraphStyle {
        var location = 0
        for _ in 0 ..< line { location = NSMaxRange((string.string as NSString).lineRange(for: NSRange(location: location, length: 0))) }
        return try #require(string.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)
    }

    @Test func indentColumnsExpandTabsToStops() {
        #expect(CodeText.indentColumns("    x") == 4)
        #expect(CodeText.indentColumns("\tx") == CodeText.tabColumns)
        #expect(CodeText.indentColumns("  \tx") == CodeText.tabColumns)
        #expect(CodeText.indentColumns("x  ") == 0)
        #expect(CodeText.indentColumns(String(repeating: " ", count: 80) + "x") == 80)
    }

    @Test func codeKeepsSourceAndHangsAtLeadingWhitespace() throws {
        let source = "func f() {\n        return 1\n" + String(repeating: " ", count: 60) + "deep\n}"
        let string = CodeText.code(source, language: "swift", font: font, lineSpacing: 0)
        #expect(string.string == source)
        #expect(try style(string, line: 0).headIndent == 0)
        #expect(try style(string, line: 1).headIndent == 8 * space)
        #expect(try style(string, line: 1).firstLineHeadIndent == 0)
        #expect(try style(string, line: 2).headIndent == CGFloat(CodeText.maximumHangingColumns) * space)
        let keyword = (source as NSString).range(of: "func")
        #expect(string.attribute(MarkdownText.codeToken, at: keyword.location, effectiveRange: nil) as? Int
            == CodeHighlighter.Kind.keyword.rawValue)
    }

    @Test func diffHoldsLineTextOnlyWithKindsAndGutter() throws {
        let lines = [DiffLine(kind: .context, text: "a"), DiffLine(kind: .deleted, text: "  b"), DiffLine(kind: .inserted, text: "c")]
        let string = CodeText.diff(lines, font: font).string
        #expect(string.string == "a\n  b\nc")
        #expect(string.attribute(MarkdownText.diffLine, at: 0, effectiveRange: nil) == nil)
        #expect(string.attribute(MarkdownText.diffLine, at: 2, effectiveRange: nil) as? Int == -1)
        #expect(string.attribute(MarkdownText.diffLine, at: 6, effectiveRange: nil) as? Int == 1)
        let deleted = try style(string, line: 1)
        #expect(deleted.firstLineHeadIndent == CodeText.diffGutter)
        #expect(deleted.headIndent == CodeText.diffGutter + 2 * space)
    }
}

struct MarkdownTableTextTests {
    private func table(_ markdown: String) throws -> MarkdownTableText {
        let document = MarkdownDocument(markdown: markdown)
        guard case let .table(alignments, header, rows) = try #require(document.blocks.first) else {
            Issue.record("table expected")
            return MarkdownTableText(alignments: [], header: [], rows: [])
        }
        return MarkdownTableText(alignments: alignments, header: header, rows: rows, inlineMath: document.inlineMath)
    }

    @Test func markdownKeepsAlignmentsAndInlineFormatting() throws {
        let text = try table("| Name | `code` | Link |\n|:--|:-:|--:|\n| **bold** *it* ~~old~~ | a \\| b | [site](https://example.com) |")
        #expect(text.text(.markdown) == """
            | Name | `code` | Link |
            |---|:-:|--:|
            | **bold** *it* ~~old~~ | a \\| b | [site](https://example.com) |
            """)
    }

    @Test func markdownRestoresInlineMath() throws {
        let text = try table("| f | cost |\n|---|---|\n| sort | $O(n \\log n)$ |")
        #expect(text.text(.markdown).hasSuffix("| sort | $O(n \\log n)$ |"))
        #expect(text.text(.tabSeparated) == "f\tcost\nsort\t$O(n \\log n)$")
    }

    @Test func tabSeparatedIsPlainTextPaddedToColumns() {
        let text = MarkdownTableText(
            alignments: [.leading, .leading, .leading],
            header: [AttributedString("a"), AttributedString("b"), AttributedString("c")],
            rows: [[AttributedString("x\ty"), AttributedString("1")]]
        )
        #expect(text.text(.tabSeparated) == "a\tb\tc\nx y\t1\t")
        #expect(text.text(.markdown) == "| a | b | c |\n|---|---|---|\n| x\ty | 1 |  |")
    }
}
