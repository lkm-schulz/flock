@testable import HerdrViewUI
import Testing

struct TextFoldTests {
    private func lines(_ count: Int) -> String { (1 ... count).map { "line \($0)" }.joined(separator: "\n") }

    @Test func textUpToTheLineLimitStaysWhole() {
        #expect(TextFold("short") == nil)
        #expect(TextFold(lines(TextFold.maxLines)) == nil)
    }

    @Test func longTextKeepsFirstAndLastLines() throws {
        let fold = try #require(TextFold(lines(2000)))
        #expect(fold.head == (1 ... 6).map { "line \($0)" }.joined(separator: "\n"))
        #expect(fold.tail == (1995 ... 2000).map { "line \($0)" }.joined(separator: "\n"))
        #expect(fold.hiddenLines == 1988)
    }

    @Test func trailingNewlineCountsAsEmptyLastLine() throws {
        let fold = try #require(TextFold(lines(200) + "\n"))
        #expect(fold.tail.hasSuffix("line 200\n"))
        #expect(fold.hiddenLines == 201 - 12)
    }

    @Test func fewVeryLongLinesFoldAndAreCut() throws {
        let line = String(repeating: "x", count: TextFold.maxBytes + 1)
        let fold = try #require(TextFold(line))
        #expect(fold.head == String(repeating: "x", count: TextFold.maxLineLength) + "\u{2026}")
        #expect(fold.tail.isEmpty)
        #expect(fold.hiddenLines == 0)
    }

    @Test func fewLongLinesAllShowInTheHead() throws {
        let long = String(repeating: "y", count: TextFold.maxBytes)
        let fold = try #require(TextFold("a\nb\n\(long)\nc"))
        #expect(fold.head.hasPrefix("a\nb\n"))
        #expect(fold.tail.isEmpty)
        #expect(fold.hiddenLines == 0)
    }

    @Test func crlfTextKeepsFirstAndLastLines() throws {
        let fold = try #require(TextFold((1 ... 2000).map { "line \($0)" }.joined(separator: "\r\n")))
        #expect(fold.head.hasPrefix("line 1\nline 2\n"))
        #expect(fold.tail.hasSuffix("line 2000"))
        #expect(fold.hiddenLines == 1988)
    }

    @Test func byteLimitCountsUTF8Bytes() {
        // 3000 emoji are 3000 characters but 12000 bytes, at the limit; one more folds.
        #expect(TextFold(String(repeating: "\u{1F600}", count: 3000)) == nil)
        #expect(TextFold(String(repeating: "\u{1F600}", count: 3001)) != nil)
    }

    @Test func lineCountCountsLFAndCRLF() {
        #expect(TextFold.lineCount("") == 1)
        #expect(TextFold.lineCount("a\nb\r\nc") == 3)
    }

    @Test func hiddenLinesFollowTheRenderedLineHeight() {
        #expect(TextFold.estimatedHiddenLines(hiddenHeight: 2000, lineHeight: 20) == 100)
        #expect(TextFold.estimatedHiddenLines(hiddenHeight: 5, lineHeight: 20) == 1)
        #expect(TextFold.estimatedHiddenLines(hiddenHeight: 0, lineHeight: 20) == 0)
    }
}
