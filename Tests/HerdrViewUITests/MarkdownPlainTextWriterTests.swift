import AppKit
@testable import HerdrViewUI
import Testing

@MainActor
struct MarkdownPlainTextWriterTests {
    private let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)

    private func text(_ markdown: String) throws -> NSAttributedString {
        let segments = MarkdownSegmentBuilder.segments(MarkdownDocument(markdown: markdown), style: style)
        try #require(segments.count == 1)
        guard case let .text(content) = segments[0] else {
            Issue.record("expected one text segment")
            return NSAttributedString()
        }
        return content.string
    }

    private func copy(_ markdown: String) throws -> String {
        let string = try text(markdown)
        return MarkdownPlainTextWriter.plainText(string, range: NSRange(location: 0, length: string.length))
    }

    /// Copy of the text between the first occurrences of `from` and `to` (both included).
    private func copy(_ markdown: String, from: String, to: String) throws -> String {
        let string = try text(markdown)
        let characters = string.string as NSString
        let start = characters.range(of: from).location
        let end = NSMaxRange(characters.range(of: to, range: NSRange(location: start, length: characters.length - start)))
        return MarkdownPlainTextWriter.plainText(string, range: NSRange(location: start, length: end - start))
    }

    @Test func dropsInlineAndHeadingSyntax() throws {
        let markdown = "# A **bold** title\n\nSome *italic*, ~~gone~~, `code` and [a link](https://example.com/a)."
        #expect(try copy(markdown) == "A bold title\n\nSome italic, gone, code and a link.")
    }

    @Test func writesAsciiListMarkersWithNesting() throws {
        #expect(try copy("- one\n- two\n  - nested\n- three") == "- one\n- two\n  - nested\n- three")
        #expect(try copy("3. three\n4. four") == "3. three\n4. four")
    }

    @Test func dropsMarkerOfItemCutAtItsStart() throws {
        #expect(try copy("- one\n- two", from: "ne", to: "two") == "ne\n- two")
    }

    @Test func dropsQuoteMarkersAndCodeFences() throws {
        #expect(try copy("> quoted **text**\n>\n> - item") == "quoted text\n\n- item")
        #expect(try copy("Before.\n\n```swift\nlet x = 1\nlet y = 2\n```\n\nAfter.") == "Before.\n\nlet x = 1\nlet y = 2\n\nAfter.")
    }

    @Test func copiesCodeInsideOneBlockUnchanged() throws {
        #expect(try copy("Text.\n\n```swift\nlet x = 1\nlet y = 2\n```", from: "x =", to: "y") == "x = 1\nlet y")
    }

    @Test func writesTablesTabSeparatedAndMathAsLatex() throws {
        #expect(try copy("Before.\n\n| a | b |\n|---|---|\n| **1** | `2` |\n\nAfter.") == "Before.\n\na\tb\n1\t2\n\nAfter.")
        #expect(try copy("cost $O(n)$ here  \nnext") == "cost O(n) here\nnext")
    }
}
