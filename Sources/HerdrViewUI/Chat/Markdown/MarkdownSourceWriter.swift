import AppKit

/// Markdown block structure of one paragraph of a `MarkdownSegment.text` string (`MarkdownText.source`).
final class MarkdownSourceLine: NSObject {
    /// Prefix of the first line: quote markers, list marker and heading hashes, for example `"> - "` or `"## "`.
    let first: String
    /// Prefix of every further line: quote markers and the indentation of list item content.
    let rest: String
    /// A blank line separates the paragraph from the previous one; false between items of a tight list.
    let blankLineBefore: Bool

    init(first: String, rest: String, blankLineBefore: Bool) {
        self.first = first
        self.rest = rest
        self.blankLineBefore = blankLineBefore
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MarkdownSourceLine else { return false }
        return first == other.first && rest == other.rest && blankLineBefore == other.blankLineBefore
    }

    override var hash: Int { first.hashValue ^ rest.hashValue }
}

/// Markdown source of a range of a string built by `MarkdownSegmentBuilder`, for copying a selection.
///
/// - A range inside one code block gives the selected code unchanged.
/// - A paragraph selected from its start gets its block prefix (quote markers, list marker, heading hashes); a paragraph
///   cut at its start gives its inline Markdown only.
/// - Code blocks are fenced with their language; tables are written in the given `TableCopyFormat`; inline math as
///   `$LaTeX$`; line breaks inside a paragraph as hard breaks (two spaces, newline).
/// - Text without Markdown attributes gives its characters, one paragraph per line.
/// - Characters of the text that are Markdown syntax stay unescaped: the result reads like the message source.
@MainActor
enum MarkdownSourceWriter {
    static func markdown(_ string: NSAttributedString, range: NSRange, tables: TableCopyFormat = .markdown) -> String {
        let characters = string.string as NSString
        let range = NSIntersectionRange(range, NSRange(location: 0, length: string.length))
        guard range.length > 0 else { return "" }
        if inOneCodeBlock(string, range) { return characters.substring(with: range) }

        var result = ""
        /// Continuation prefix of the previous paragraph and whether it held a list marker only.
        var previous: (rest: String, bare: Bool)?
        var fence: (block: MarkdownCodeBlock, rest: String, marks: String)?
        var location = range.location
        while location < NSMaxRange(range) {
            var start = 0, end = 0, contentsEnd = 0
            characters.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            location = end
            let contents = NSRange(location: start, length: contentsEnd - start)
            let selected = NSIntersectionRange(contents, range)
            // A selection starting at a paragraph end, or an empty paragraph outside the range.
            guard selected.length > 0 || (contents.length == 0 && NSLocationInRange(start, range)) else { continue }

            let source = string.attribute(MarkdownText.source, at: start, effectiveRange: nil) as? MarkdownSourceLine
            let block = string.attribute(MarkdownText.codeBlock, at: start, effectiveRange: nil) as? MarkdownCodeBlock
            let rest = source?.rest ?? ""
            if let open = fence, open.block !== block {
                result += "\n" + open.rest + open.marks
                fence = nil
            }
            if let previous {
                let blank = (source?.blankLineBefore ?? false) && !previous.bare && (block == nil || fence == nil)
                result += blank ? "\n" + sharedQuoteMarkers(previous.rest, rest) + "\n" : "\n"
            }

            if let block {
                if fence == nil {
                    let marks = fenceMarks(block.source)
                    result += rest + marks + (block.language ?? "") + "\n"
                    fence = (block, rest, marks)
                }
                result += rest + characters.substring(with: selected.length > 0 ? selected : contents)
                previous = (rest, false)
                continue
            }

            var markerEnd = start
            if contents.length > 0 {
                var marker = NSRange()
                if string.attribute(MarkdownText.listMarker, at: start, longestEffectiveRange: &marker, in: contents) != nil {
                    markerEnd = NSMaxRange(marker)
                }
            }
            let whole = selected.location <= markerEnd || contents.length == 0
            let bodyStart = max(selected.location, markerEnd)
            let body = inline(string, NSRange(location: bodyStart, length: max(0, NSMaxRange(selected) - bodyStart)), tables: tables)
                .replacingOccurrences(of: "\n", with: "\n" + rest)
            let prefix = whole ? source?.first ?? "" : ""
            result += body.isEmpty ? prefix.trimmingTrailingWhitespace : prefix + body
            previous = (rest, body.isEmpty && source != nil)
        }
        if let fence { result += "\n" + fence.rest + fence.marks }
        return result
    }

    private static func inOneCodeBlock(_ string: NSAttributedString, _ range: NSRange) -> Bool {
        var effective = NSRange()
        let block = string.attribute(MarkdownText.codeBlock, at: range.location, longestEffectiveRange: &effective, in: range)
        return block != nil && NSEqualRanges(effective, range)
    }

    /// Inline Markdown of `range`; line breaks inside the paragraph and between table lines as `\n`.
    private static func inline(_ string: NSAttributedString, _ range: NSRange, tables: TableCopyFormat) -> String {
        guard range.length > 0 else { return "" }
        let characters = string.string as NSString
        var runs: [MarkdownInlineRun] = []
        string.enumerateAttributes(in: range) { attributes, range, _ in
            if let math = attributes[.attachment] as? MathAttachment {
                runs.append(MarkdownInlineRun(text: String(repeating: "$\(math.latex)$", count: range.length), verbatim: true))
            } else if let table = attributes[.attachment] as? MarkdownTableAttachment {
                let text = Array(repeating: table.copyText(tables), count: range.length).joined(separator: "\n\n")
                runs.append(MarkdownInlineRun(text: text, verbatim: true))
            } else {
                let intent = InlinePresentationIntent(rawValue: attributes[MarkdownText.inlineIntent] as? UInt ?? 0)
                let breakText = intent.contains(.code) ? " " : "  \n"
                let text = characters.substring(with: range).replacingOccurrences(of: MarkdownText.lineSeparator, with: breakText)
                let link = (attributes[.link] as? URL) ?? (attributes[.link] as? String).flatMap(URL.init(string:))
                runs.append(MarkdownInlineRun(text: text, intent: intent, link: link))
            }
        }
        return MarkdownInlineWriter.markdown(runs)
    }

    /// Quote markers both prefixes share, for the blank line between two paragraphs (`">"` inside a quote).
    private static func sharedQuoteMarkers(_ previous: String, _ next: String) -> String {
        String(zip(previous, next).prefix { $0 == $1 }.map(\.0)).trimmingTrailingWhitespace
    }

    /// Backticks of a fence longer than every backtick run in `source`.
    private static func fenceMarks(_ source: String) -> String {
        String(repeating: "`", count: max(3, longestRun(of: "`", in: source) + 1))
    }
}

/// Run of inline text with its Markdown formatting.
struct MarkdownInlineRun: Equatable {
    var text: String
    /// Emphasis, strong, strikethrough and code; other intents are ignored.
    var intent: InlinePresentationIntent = []
    var link: URL?
    /// Written as is, outside code spans: inline math as `$LaTeX$`, tables.
    var verbatim = false
}

/// Inline Markdown of formatted runs: `**strong**`, `*emphasis*`, `~~strikethrough~~`, `` `code` ``, `[text](url)`.
///
/// Spans continue across runs (`**a [b](u)**`); whitespace at span edges moves outside the delimiters, so every
/// delimiter is flanking. Link text equal to its URL is written as the bare URL.
enum MarkdownInlineWriter {
    private enum Span: Equatable {
        case link(URL)
        case strikethrough, strong, emphasis

        var opening: String {
            switch self {
            case .link: "["
            case .strikethrough: "~~"
            case .strong: "**"
            case .emphasis: "*"
            }
        }

        var closing: String {
            switch self {
            case let .link(url):
                let destination = url.absoluteString
                return destination.contains(where: { "()<> ".contains($0) }) ? "](<\(destination)>)" : "](\(destination))"
            default: return opening
            }
        }
    }

    static func markdown(_ runs: [MarkdownInlineRun]) -> String {
        var result = ""
        var open: [Span] = []
        func close(_ span: Span) {
            let trailing = result.reversed().prefix(while: \.isWhitespace).count
            let whitespace = result.suffix(trailing)
            result.removeLast(trailing)
            result += span.closing + whitespace
        }
        for run in merged(runs) {
            let isCode = !run.verbatim && run.intent.contains(.code)
            // Whitespace keeps the open spans, so a space between two bold words stays inside one span.
            if !isCode, run.text.allSatisfy(\.isWhitespace) {
                result += run.text
                continue
            }
            let wanted = spans(run)
            let kept = open.prefix(while: wanted.contains).count
            for span in open[kept...].reversed() { close(span) }
            open.removeLast(open.count - kept)
            var text = Substring(run.text)
            let leading = text.prefix(while: \.isWhitespace)
            text.removeFirst(leading.count)
            result += leading
            for span in wanted where !open.contains(span) {
                result += span.opening
                open.append(span)
            }
            result += isCode ? codeSpan(String(text)) : String(text)
        }
        for span in open.reversed() { close(span) }
        return result
    }

    /// Spans of `run`, outermost first.
    private static func spans(_ run: MarkdownInlineRun) -> [Span] {
        var spans: [Span] = []
        if !run.verbatim {
            if run.intent.contains(.strikethrough) { spans.append(.strikethrough) }
            if run.intent.contains(.stronglyEmphasized) { spans.append(.strong) }
            if run.intent.contains(.emphasized) { spans.append(.emphasis) }
        }
        // Innermost: Foundation drops emphasis inside link text (`[**a**](u)` parses as a plain link).
        if let link = run.link { spans.append(.link(link)) }
        return spans
    }

    /// Joins neighbouring runs of equal formatting (text attributes split code spans) and drops links whose text is
    /// their URL.
    private static func merged(_ runs: [MarkdownInlineRun]) -> [MarkdownInlineRun] {
        var result: [MarkdownInlineRun] = []
        for run in runs where !run.text.isEmpty {
            if let last = result.last, !last.verbatim, !run.verbatim, last.intent == run.intent, last.link == run.link {
                result[result.count - 1].text += run.text
            } else {
                result.append(run)
            }
        }
        var index = 0
        while index < result.count {
            guard let link = result[index].link else {
                index += 1
                continue
            }
            var end = index
            while end < result.count, result[end].link == link { end += 1 }
            let text = result[index ..< end].map(\.text).joined()
            if text == link.absoluteString || "mailto:" + text == link.absoluteString {
                for position in index ..< end { result[position].link = nil }
            }
            index = end
        }
        return result
    }

    private static func codeSpan(_ text: String) -> String {
        let fence = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
        let padded = text.hasPrefix("`") || text.hasSuffix("`") || (text.hasPrefix(" ") && text.hasSuffix(" "))
        return padded ? "\(fence) \(text) \(fence)" : "\(fence)\(text)\(fence)"
    }
}

private func longestRun(of character: Character, in text: String) -> Int {
    var longest = 0, current = 0
    for each in text {
        current = each == character ? current + 1 : 0
        longest = max(longest, current)
    }
    return longest
}

private extension String {
    var trimmingTrailingWhitespace: String {
        String(reversed().drop(while: \.isWhitespace).reversed())
    }
}
