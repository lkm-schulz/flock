import AppKit
@testable import HerdrViewUI
import Testing

@MainActor
struct MarkdownSourceWriterTests {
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

    private func copy(_ markdown: String, tables: TableCopyFormat = .markdown) throws -> String {
        let string = try text(markdown)
        return MarkdownSourceWriter.markdown(string, range: NSRange(location: 0, length: string.length), tables: tables)
    }

    /// Copy of the text between the first occurrences of `from` and `to` (both included).
    private func copy(_ markdown: String, from: String, to: String) throws -> String {
        let string = try text(markdown)
        let characters = string.string as NSString
        let start = characters.range(of: from).location
        let end = NSMaxRange(characters.range(of: to, range: NSRange(location: start, length: characters.length - start)))
        return MarkdownSourceWriter.markdown(string, range: NSRange(location: start, length: end - start))
    }

    @Test func preservesAbsoluteLinkDestination() throws {
        let source = "[notes](/docs/notes.md)"
        #expect(try copy(source) == source)
    }

    @Test(arguments: [
        "# Title\n\nSome **bold**, *italic*, ~~gone~~, `code` and [a link](https://example.com/a).",
        "Line one  \nline two",
        "***both*** and *em **strong** em* and **[bold link](https://example.com)**",
        "Visit https://example.com/x today, or <mailto:a@example.com>.",
        "Ticks `` a`b `` here",
        "- one\n- two\n  - nested\n  - nested two\n- three",
        "3. three\n4. four\n\n   second paragraph",
        "> quoted **text**\n>\n> - item in quote\n> - another",
        "- > quote in item\n- plain",
        "Before.\n\n```swift\nlet x = 1\n\nlet y = \"```\"\n```\n\nAfter.",
        "- item\n\n  ```sh\n  echo hi\n  ```",
        "- ```sh\n  echo hi\n  ```",
        "> Quote:\n>\n> ```\n> quoted code\n> ```",
        "Before.\n\n| a | b |\n|---|--:|\n| **1** | `2` |\n\nAfter.",
        "cost $O(n)$ here",
    ])
    func wholeTextCopiesToEquivalentMarkdown(_ markdown: String) throws {
        let copied = try copy(markdown)
        #expect(MarkdownDocument(markdown: copied) == MarkdownDocument(markdown: markdown), "copied:\n\(copied)")
    }

    @Test func wholeTextKeepsSourceSyntax() throws {
        let markdown = "## Plan\n\n1. Read **all** of `main.swift`\n2. Fix it\n   - quickly\n\n> Note"
        #expect(try copy(markdown) == markdown)
    }

    @Test func selectionInsideParagraphGivesInlineMarkdownOnly() throws {
        #expect(try copy("# A **bold** title", from: "bold", to: "title") == "**bold** title")
        #expect(try copy("- item with `code` here", from: "with", to: "code") == "with `code`")
    }

    @Test func selectionFromMiddleOfParagraphPrefixesFollowingParagraphs() throws {
        #expect(try copy("- one\n- two\n- three", from: "ne", to: "two") == "ne\n- two")
    }

    @Test func selectionInsideCodeBlockGivesCode() throws {
        #expect(try copy("Text.\n\n```swift\nlet x = 1\nlet y = 2\n```", from: "x =", to: "y") == "x = 1\nlet y")
    }

    @Test func selectionLeavingCodeBlockFencesIt() throws {
        let copied = try copy("```swift\nlet x = 1\n```\n\nAfter **this**.", from: "x", to: "this")
        #expect(copied == "```swift\nx = 1\n```\n\nAfter **this**")
    }

    @Test func tablesFollowCopyFormat() throws {
        let markdown = "Before.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter."
        #expect(try copy(markdown) == markdown)
        #expect(try copy(markdown, tables: .tabSeparated) == "Before.\n\na\tb\n1\t2\n\nAfter.")
    }

    @Test func textWithoutMarkdownAttributesCopiesAsIs() {
        let string = NSAttributedString(string: "a *b*\nc")
        #expect(MarkdownSourceWriter.markdown(string, range: NSRange(location: 0, length: string.length)) == "a *b*\nc")
    }

    @Test func inlineWriterKeepsSpansAcrossRunsAndMovesWhitespaceOutside() {
        let runs = [
            MarkdownInlineRun(text: "a ", intent: .stronglyEmphasized),
            MarkdownInlineRun(text: " "),
            MarkdownInlineRun(text: "b", intent: .stronglyEmphasized),
            MarkdownInlineRun(text: " c"),
        ]
        #expect(MarkdownInlineWriter.markdown(runs) == "**a  b** c")
    }
}
