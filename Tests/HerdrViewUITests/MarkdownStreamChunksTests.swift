@testable import HerdrViewUI
import Testing

struct MarkdownStreamChunksTests {
    private func chunks(_ text: String, minimum: Int = 10) -> [String] {
        MarkdownStreamChunks.chunks(text, minimumLength: minimum).map(String.init)
    }

    @Test func cutsAtBlankLinesBetweenBlocks() {
        let text = "First paragraph.\n\nSecond paragraph.\n\n# Heading\n\nTail\n"
        #expect(chunks(text) == ["First paragraph.", "Second paragraph.", "# Heading", "Tail\n"])
        // Shorter than the minimum: paragraphs join until the chunk is long enough.
        #expect(chunks(text, minimum: 30) == ["First paragraph.\n\nSecond paragraph.", "# Heading\n\nTail\n"])
    }

    @Test func keepsFencesMathListsAndIndentedBlocksWhole() {
        let fence = "Intro text here.\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nAfter the fence.\n"
        #expect(chunks(fence) == ["Intro text here.", "```swift\nlet a = 1\n\nlet b = 2\n```", "After the fence.\n"])
        let math = "Intro text here.\n\n$$\nx\n\ny\n$$\n\nAfter the math.\n"
        #expect(chunks(math) == ["Intro text here.", "$$\nx\n\ny\n$$", "After the math.\n"])
        let list = "Intro text here.\n\n- one item\n\n- two item\n\n  continued\n\n1. first\n\n2. second\n\nAfter the list.\n"
        // A list item never starts a chunk, so the list stays with the paragraph before it.
        #expect(chunks(list) == ["Intro text here.\n\n- one item\n\n- two item\n\n  continued\n\n1. first\n\n2. second", "After the list.\n"])
    }

    @Test func cutsOnlyBeforeACompleteLine() {
        #expect(chunks("Paragraph one.\n\n") == ["Paragraph one.\n\n"])
        #expect(chunks("Paragraph one.\n\n- ite") == ["Paragraph one.\n\n- ite"])
        #expect(chunks("Paragraph one.\n\nNext\n") == ["Paragraph one.", "Next\n"])
    }

    @Test func earlierChunksStayAsTheTextGrows() {
        let text = """
            Some intro paragraph that is long enough.

            - a list item
            - another item

            ```
            code

            more code
            ```

            $$
            a

            b
            $$

            Closing paragraph with words.

            1. ordered
            2. items

            Last words.
            """
        var previous: [String] = []
        for end in text.indices + [text.endIndex] {
            let current = chunks(String(text[..<end]), minimum: 8)
            #expect(Array(current.prefix(max(0, previous.count - 1))) == Array(previous.dropLast()), "prefix length \(text.distance(from: text.startIndex, to: end))")
            #expect(current.count >= previous.count)
            previous = current
        }
        #expect(previous.count == 4)
    }
}
