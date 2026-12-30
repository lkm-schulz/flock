import Foundation

/// Rewrites chat Markdown before parsing, for line breaks and math the Markdown parser would otherwise lose.
///
/// - A single newline inside prose becomes a hard break (two trailing spaces), so a line break renders as one,
///   as in the Claude Code terminal; CommonMark would join the lines with a space.
/// - Display math (`$$…$$`, `\[…\]`) becomes a ```` ```math ```` fence.
/// - Inline math (`\(…\)`, and `$…$` with non-space next to both dollars and no word character after the closing one)
///   becomes the placeholder `U+E100 <index> U+E101`; `inlineMath[index]` holds the LaTeX.
///   The strict `$…$` rule keeps prices like "$5 and $10" as text.
/// - Fenced code blocks and code spans are never rewritten.
enum MarkdownPreprocessor {
    static let placeholderStart: Character = "\u{E100}"
    static let placeholderEnd: Character = "\u{E101}"

    struct Output: Hashable {
        var markdown: String
        var inlineMath: [String]
    }

    static func rewrite(_ markdown: String) -> Output {
        guard markdown.contains("\n") || markdown.contains("$") || markdown.contains("\\") else {
            return Output(markdown: markdown, inlineMath: [])
        }
        var output: [String] = []
        var prose: [String] = []
        var math: [String] = []
        var fence: String?

        func flushProse() {
            guard !prose.isEmpty else { return }
            output.append(rewriteProse(hardBreaks(prose).joined(separator: "\n"), math: &math))
            prose = []
        }

        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                output.append(line)
                let closes = trimmed.hasPrefix(open) && trimmed.drop(while: { $0 == open.first }).allSatisfy(\.isWhitespace)
                if closes { fence = nil }
            } else if let marker = fenceMarker(trimmed) {
                flushProse()
                output.append(line)
                fence = marker
            } else {
                prose.append(line)
            }
        }
        flushProse()
        return Output(markdown: output.joined(separator: "\n"), inlineMath: math)
    }

    /// Opening fence marker of a trimmed line: three or more backticks or tildes.
    static func fenceMarker(_ trimmed: String) -> String? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let marker = trimmed.prefix(while: { $0 == first })
        guard marker.count >= 3 else { return nil }
        // A backtick fence info string cannot contain backticks (CommonMark).
        if first == "`", trimmed.dropFirst(marker.count).contains("`") { return nil }
        return String(marker)
    }

    /// Lines with two trailing spaces where a non-blank line follows.
    /// Block ends need no exception: CommonMark ignores a hard break at the end of a block, and table cells and
    /// headings drop trailing spaces.
    private static func hardBreaks(_ lines: [String]) -> [String] {
        lines.indices.map { index in
            let line = lines[index]
            let next = index + 1 < lines.count ? lines[index + 1] : ""
            if next.allSatisfy(\.isWhitespace) || line.allSatisfy(\.isWhitespace) { return line }
            if line.hasSuffix("  ") || line.hasSuffix("\\") { return line }
            return line + "  "
        }
    }

    private static let displayMath = [
        try! NSRegularExpression(pattern: #"\$\$(.+?)\$\$"#, options: .dotMatchesLineSeparators),
        try! NSRegularExpression(pattern: #"\\\[(.+?)\\\]"#, options: .dotMatchesLineSeparators),
    ]
    private static let inlineMath = [
        try! NSRegularExpression(pattern: #"\\\((.+?)\\\)"#),
        try! NSRegularExpression(pattern: #"(?<![\\$\w])\$(?![\s$])([^$\n]+?)(?<![\s\\])\$(?![\w$])"#),
    ]
    private static let codeSpan = try! NSRegularExpression(pattern: #"`+[^`\n]*`+"#)

    private static func rewriteProse(_ text: String, math: inout [String]) -> String {
        guard text.contains("$") || text.contains("\\") else { return text }
        var spans: [String] = []
        // Code spans are swapped for U+E000 <index> U+E001 while math is rewritten, then restored.
        var result = replace(codeSpan, in: text) { match in
            spans.append(match)
            return "\u{E000}\(spans.count - 1)\u{E001}"
        }
        for regex in displayMath {
            result = replace(regex, group: 1, in: result) { latex in
                "\n\n```math\n\(latex.trimmingCharacters(in: .whitespacesAndNewlines))\n```\n\n"
            }
        }
        for regex in inlineMath {
            result = replace(regex, group: 1, in: result) { latex in
                math.append(latex.trimmingCharacters(in: .whitespaces))
                return "\(placeholderStart)\(math.count - 1)\(placeholderEnd)"
            }
        }
        for (index, span) in spans.enumerated() {
            result = result.replacingOccurrences(of: "\u{E000}\(index)\u{E001}", with: span)
        }
        return result
    }

    /// Replaces every match; `transform` receives capture `group` (0 = whole match).
    private static func replace(
        _ regex: NSRegularExpression, group: Int = 0, in text: String, transform: (String) -> String
    ) -> String {
        let ns = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            result += transform(ns.substring(with: match.range(at: group)))
            last = match.range.location + match.range.length
        }
        return result + ns.substring(from: last)
    }
}
