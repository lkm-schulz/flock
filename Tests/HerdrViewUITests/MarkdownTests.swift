import Foundation
@testable import HerdrViewUI
import Testing

struct MarkdownPreprocessorTests {
    @Test func displayMathBecomesMathFence() {
        let output = MarkdownPreprocessor.rewrite("Before\n$$\nx^2\n$$\nAfter")
        #expect(output.markdown.contains("```math\nx^2\n```"))
    }

    @Test func inlineMathBecomesPlaceholder() {
        let output = MarkdownPreprocessor.rewrite(#"Cost \(O(1)\) and $n^2$ steps"#)
        #expect(output.inlineMath == ["O(1)", "n^2"])
        #expect(!output.markdown.contains("$"))
        #expect(output.markdown.contains(MarkdownPreprocessor.placeholderStart))
    }

    @Test func pricesStayText() {
        let output = MarkdownPreprocessor.rewrite("Costs $5 and $10 per month")
        #expect(output.inlineMath.isEmpty)
        #expect(output.markdown == "Costs $5 and $10 per month")
    }

    @Test func codeIsNeverRewritten() {
        let markdown = "Use `$x$` here\n```\n$$a$$ \\(b\\)\n```"
        let output = MarkdownPreprocessor.rewrite(markdown)
        #expect(output.inlineMath.isEmpty)
        #expect(output.markdown == markdown)
    }
}

struct MarkdownDocumentTests {
    @Test func singleNewlineIsLineBreak() {
        let document = MarkdownDocument(markdown: "one\ntwo\n\nthree\n- a\n- b\n\n| A |\n| - |\n| 1 |")
        guard document.blocks.count == 4 else {
            Issue.record("blocks: \(document.blocks)")
            return
        }
        if case let .paragraph(text) = document.blocks[0] {
            #expect(String(text.characters) == "one\ntwo")
        } else { Issue.record("paragraph expected") }
        if case let .paragraph(text) = document.blocks[1] {
            #expect(String(text.characters) == "three")
        } else { Issue.record("paragraph expected") }
        if case let .list(_, items) = document.blocks[2], case let .paragraph(text) = items.first?.blocks.first {
            #expect(String(text.characters) == "a")
        } else { Issue.record("list expected") }
        if case let .table(_, header, rows) = document.blocks[3] {
            #expect(header.map { String($0.characters) } == ["A"])
            #expect(rows.map { $0.map { String($0.characters) } } == [["1"]])
        } else { Issue.record("table expected") }
    }

    @Test func parsesBlockStructure() {
        let document = MarkdownDocument(markdown: """
            # Title

            Text with **bold**.

            - one
            - two

            ```swift
            let x = 1
            ```

            | A | B |
            | :-- | --: |
            | 1 | 2 |
            """)
        guard document.blocks.count == 5 else {
            Issue.record("blocks: \(document.blocks)")
            return
        }
        if case let .heading(level, text) = document.blocks[0] {
            #expect(level == 1)
            #expect(String(text.characters) == "Title")
        } else { Issue.record("heading expected") }
        if case let .list(ordered, items) = document.blocks[2] {
            #expect(!ordered)
            #expect(items.count == 2)
        } else { Issue.record("list expected") }
        #expect(document.blocks[3] == .code(language: "swift", source: "let x = 1"))
        if case let .table(alignments, header, rows) = document.blocks[4] {
            #expect(alignments == [.leading, .trailing])
            #expect(header.map { String($0.characters) } == ["A", "B"])
            #expect(rows.count == 1)
        } else { Issue.record("table expected") }
    }

    @Test func orderedListKeepsStartNumber() {
        let document = MarkdownDocument(markdown: "3. three\n4. four")
        guard case let .list(ordered, items) = document.blocks.first else {
            Issue.record("list expected")
            return
        }
        #expect(ordered)
        #expect(items.map(\.ordinal) == [3, 4])
    }

    @Test func displayMathBecomesMathCodeBlock() {
        let document = MarkdownDocument(markdown: "$$\nE = mc^2\n$$")
        #expect(document.blocks == [.code(language: "math", source: "E = mc^2")])
    }
}

struct CodeHighlighterTests {
    private func kinds(_ source: String, _ language: String?) -> [(CodeHighlighter.Kind, String)] {
        CodeHighlighter.tokens(source, language: language).map { ($0.kind, (source as NSString).substring(with: $0.range)) }
    }

    @Test func swiftTokens() {
        let tokens = kinds(#"let name = "x" // note"#, "swift")
        #expect(tokens.contains { $0 == (.keyword, "let") })
        #expect(tokens.contains { $0 == (.string, #""x""#) })
        #expect(tokens.contains { $0 == (.comment, "// note") })
    }

    @Test func hashCommentLanguages() {
        let tokens = kinds("echo 1 # done", "bash")
        #expect(tokens.contains { $0 == (.comment, "# done") })
    }

    @Test func shellHasNoTypeNames() {
        let tokens = kinds("cd /Users/me/Code && UMBRA_URL=x umbra status", "sh")
        #expect(!tokens.contains { $0.0 == .type })
    }

    @Test func fenceWithoutLanguageStaysPlain() {
        #expect(kinds("No results for \"x\" in 3 files // done", nil).isEmpty)
    }

    @Test func unknownLanguageStaysPlain() {
        #expect(kinds("No results for \"x\"", "klingon").isEmpty)
    }

    @Test func capitalisedWordIsNotATypeWithoutLanguage() {
        #expect(!kinds("No such file\nNone found", nil).contains { $0.0 == .type })
        #expect(!kinds("No such file", "yaml").contains { $0.0 == .type })
        #expect(!kinds("SELECT Name FROM Users", "sql").contains { $0.0 == .type })
    }

    @Test func typeNamesInTypedLanguages() {
        #expect(kinds("let x: Foo = Bar()", "swift").contains { $0 == (.type, "Foo") })
        #expect(kinds("class Foo(Base):", "python").contains { $0 == (.type, "Foo") })
        #expect(!kinds("let MAX_SIZE = 1", "swift").contains { $0.0 == .type })
    }

    @Test func keywordsBelongToTheirLanguage() {
        #expect(kinds("def f(): pass", "python").contains { $0 == (.keyword, "def") })
        #expect(!kinds("def f()", "swift").contains { $0 == (.keyword, "def") })
        #expect(!kinds("for x in y and not z", "swift").contains { $0 == (.keyword, "and") })
        #expect(kinds("select * from t", "sql").contains { $0 == (.keyword, "select") })
        #expect(!kinds("select * from t", "python").contains { $0 == (.keyword, "select") })
    }

    @Test func aliasesStayKnown() {
        #expect(kinds("if true; then", "sh").contains { $0 == (.keyword, "then") })
        #expect(kinds("const x = 1", "ts").contains { $0 == (.keyword, "const") })
    }

    @Test func diffLines() {
        let tokens = kinds("+added\n-removed\n context", "diff")
        #expect(tokens.contains { $0 == (.inserted, "+added") })
        #expect(tokens.contains { $0 == (.deleted, "-removed") })
    }

    @Test func markdownBlocks() {
        let source = "# Title\n> quoted\n---\n- item\n2. second\n#hashtag"
        let tokens = kinds(source, "markdown")
        #expect(tokens.contains { $0 == (.keyword, "# Title") })
        #expect(tokens.contains { $0 == (.comment, "> quoted") })
        #expect(tokens.contains { $0 == (.comment, "---") })
        #expect(tokens.contains { $0 == (.keyword, "-") })
        #expect(tokens.contains { $0 == (.keyword, "2.") })
        #expect(!tokens.contains { $0.1 == "#hashtag" })
    }

    @Test func markdownInlineSpans() {
        let tokens = kinds("Run `swift test`, see [docs](https://x.dev), **bold** and *it* or _it_; snake_case_name", "md")
        #expect(tokens.contains { $0 == (.string, "`swift test`") })
        #expect(tokens.contains { $0 == (.type, "[docs](https://x.dev)") })
        #expect(tokens.contains { $0 == (.number, "**bold**") })
        #expect(tokens.contains { $0 == (.number, "*it*") })
        #expect(tokens.contains { $0 == (.number, "_it_") })
        #expect(!tokens.contains { $0.1.contains("case") })
    }

    /// A fenced block inside Markdown is code: no heading or emphasis inside it, until its closing fence.
    @Test func markdownFencedCode() {
        let source = "Intro\n```sh\n# not a heading\n*x*\n```\n# Heading"
        let tokens = kinds(source, "markdown")
        #expect(tokens.contains { $0 == (.string, "# not a heading") })
        #expect(!tokens.contains { $0 == (.keyword, "# not a heading") })
        #expect(tokens.contains { $0 == (.keyword, "# Heading") })
        #expect(kinds("~~~\n```\n# inside\n~~~\n# out", "markdown").contains { $0 == (.string, "# inside") })
    }

    @Test func markdownFencesNestAndQuote() {
        let listed = kinds("1. Step\n    ```sh\n    *.md _x_\n    ```\n- after", "markdown")
        #expect(listed.contains { $0 == (.string, "    *.md _x_") })
        #expect(listed.contains { $0 == (.keyword, "-") })
        let quoted = kinds("> ```sh\n> # c\n> ```\n> quote", "markdown")
        #expect(quoted.contains { $0 == (.string, "> # c") })
        #expect(quoted.contains { $0 == (.comment, "> quote") })
        // A closing run shorter than the opener stays inside the block.
        #expect(kinds("````\n```\n# in\n````", "markdown").contains { $0 == (.string, "# in") })
    }

    @Test func markdownGlobsAndMixedRulesStayPlain() {
        #expect(!kinds("ls *.txt *.md and x *a b * y", "markdown").contains { $0.0 == .number })
        #expect(!kinds("-*-", "markdown").contains { $0.0 == .comment })
        #expect(kinds("***both***", "markdown").contains { $0 == (.number, "***both***") })
    }

    /// Unclosed openers on one line at the length limit: each opener scans at most `inlineSpan` characters.
    @Test(arguments: ["[", "![", "**a ", "[a](", "`a", "_a "])
    func markdownLongLineStaysFast(_ unit: String) {
        let line = String(repeating: unit, count: CodeHighlighter.maximumLength / unit.utf16.count)
        let elapsed = ContinuousClock().measure { _ = CodeHighlighter.tokens(line, language: "markdown") }
        #expect(elapsed < .seconds(1))
    }

    @Test func oversizedSourceStaysPlain() {
        let source = String(repeating: "let x = 1\n", count: CodeHighlighter.maximumLength / 10 + 1)
        #expect(CodeHighlighter.tokens(source, language: "swift").isEmpty)
    }
}
