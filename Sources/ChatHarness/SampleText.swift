import AgentKit
/// Assistant-style Markdown for screenshots and the benchmark.
enum SampleText {
    static let prose = """
        The parser fails on **multi-line** tool results because `TranscriptParser.records(line:)` splits on `\\n` \
        before decoding. Moving the split after JSON decoding fixes it; see [the CommonMark spec](https://spec.commonmark.org).
        """

    static let list = """
        Changes:

        1. Decode each line as JSON first.
        2. Keep `tool_result` content as a single string.
        3. Add a regression test with a *multi-line* result.

        - Unchanged: entry IDs stay stable across re-parses.
        - Risk: none for existing transcripts.
        """

    static let code = """
        Here is the fix:

        ```swift
        public static func records(line: Data) -> [TranscriptRecord] {
            guard let json = try? JSONValue.parse(line) else { return [] }
            // Results keep their newlines.
            return decode(json).map { .entry($0) }
        }
        ```
        """

    static let table = """
        | Variant | Median | IQR |
        |---|---:|---:|
        | Textual | 120 ms | 8 ms |
        | MarkdownUI | 410 ms | 22 ms |
        """

    static let math = """
        The cost grows as $O(n \\log n)$ with the number of entries:

        $$
        T(n) = \\sum_{i=1}^{n} \\frac{c}{i} \\approx c \\ln n
        $$
        """

    static let quote = """
        > Claude Code writes one JSON object per line; a line never spans records.

        Prices like $5 and $10 stay text.
        """

    static let mermaid = """
        ```mermaid
        flowchart LR
            Herdr --> Socket --> HerdrKit --> UI
        ```
        """

    /// Deterministic mix, weighted towards plain prose like real transcripts.
    static func messages(count: Int, only: String? = nil) -> [String] {
        let all = ["prose": prose, "list": list, "code": code, "table": table, "quote": quote, "math": math]
        let pattern = only.flatMap { all[$0] }.map { [$0] } ?? [prose, list, prose, code, prose, table, prose, quote, list, math]
        return (0 ..< count).map { "Message \($0)\n\n" + pattern[$0 % pattern.count] }
    }
}
