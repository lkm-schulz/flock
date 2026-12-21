import Foundation

/// Splits Markdown that grows by appends into chunks rendered one by one, so a delta parses and lays out only the last
/// chunk instead of the whole text.
///
/// Contract (pure):
/// - Chunks cut at a blank line between top-level blocks: outside fenced code (```` ``` ````, `~~~`) and display math
///   (`$$`), and only before a complete line that starts a new block (not indented, not a list item, so a loose list or
///   a list item continuation stays in one chunk). The blank lines at a cut belong to no chunk.
/// - A chunk is at least `minimumLength` characters, except the last one.
/// - Stable under appends: every chunk of `text` other than the last is also a chunk of `text + more`, at the same
///   index. Only the last chunk changes while the text grows.
enum MarkdownStreamChunks {
    static let minimumLength = 1500

    static func chunks(_ text: String, minimumLength: Int = minimumLength) -> [Substring] {
        var chunks: [Substring] = []
        var chunkStart = text.startIndex
        var fence: (marker: Character, length: Int)?
        var inMath = false
        var lineStart = text.startIndex
        var blankStart: String.Index?

        while let newline = text[lineStart...].firstIndex(of: "\n") {
            let line = text[lineStart..<newline]
            let next = text.index(after: newline)
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.isEmpty {
                if fence == nil, !inMath, blankStart == nil { blankStart = lineStart }
            } else {
                if let start = blankStart, fence == nil, !inMath, Self.startsBlock(line),
                   text.distance(from: chunkStart, to: start) >= minimumLength {
                    // `start` follows the newline of the line before the blank line.
                    chunks.append(text[chunkStart..<text.index(before: start)])
                    chunkStart = lineStart
                }
                blankStart = nil
                Self.track(trimmed, fence: &fence, inMath: &inMath)
            }
            lineStart = next
        }
        chunks.append(text[chunkStart...])
        return chunks
    }

    /// A complete line that opens a top-level block other than a list item.
    private static func startsBlock(_ line: Substring) -> Bool {
        guard let first = line.first, first != " ", first != "\t" else { return false }
        if ["-", "*", "+"].contains(first) {
            let rest = line.dropFirst()
            return !(rest.first == " " || rest.first == "\t" || rest.isEmpty)
        }
        let digits = line.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 9 {
            let rest = line.dropFirst(digits.count)
            if let marker = rest.first, marker == "." || marker == ")" {
                let after = rest.dropFirst()
                return !(after.isEmpty || after.first == " " || after.first == "\t")
            }
        }
        return true
    }

    private static func track(_ trimmed: Substring, fence: inout (marker: Character, length: Int)?, inMath: inout Bool) {
        if let open = fence {
            let run = trimmed.prefix(while: { $0 == open.marker })
            if run.count >= open.length, trimmed.dropFirst(run.count).allSatisfy(\.isWhitespace) { fence = nil }
            return
        }
        if let marker = trimmed.first, marker == "`" || marker == "~" {
            let run = trimmed.prefix(while: { $0 == marker })
            if run.count >= 3 {
                fence = (marker, run.count)
                return
            }
        }
        if trimmed.hasPrefix("$$") {
            // `$$x$$` on one line opens and closes.
            let closesOnLine = trimmed.count > 2 && trimmed.trimmingCharacters(in: .whitespaces).hasSuffix("$$")
            if inMath || !closesOnLine { inMath.toggle() }
        } else if inMath, trimmed.trimmingCharacters(in: .whitespaces).hasSuffix("$$") {
            inMath = false
        }
    }
}
