import AppKit

/// Plain text of a range of a string built by `MarkdownSegmentBuilder`, for Copy as Plain Text: the rendered text
/// without Markdown syntax, ASCII list markers.
///
/// - A range inside one code block gives the selected code unchanged.
/// - Blocks are separated by a blank line, list items and code lines by a line break, as rendered.
/// - A list item selected from its start gets `- ` or its number (`1. `), indented like its Markdown source.
/// - Code blocks give their code without fences; tables are tab-separated; inline math is its LaTeX source.
/// - Line breaks inside a paragraph become newlines.
@MainActor
enum MarkdownPlainTextWriter {
    static func plainText(_ string: NSAttributedString, range: NSRange) -> String {
        let characters = string.string as NSString
        let range = NSIntersectionRange(range, NSRange(location: 0, length: string.length))
        guard range.length > 0 else { return "" }

        var result = ""
        var previousBlock: MarkdownCodeBlock?
        var first = true
        var location = range.location
        while location < NSMaxRange(range) {
            var start = 0, end = 0, contentsEnd = 0
            characters.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            location = end
            let contents = NSRange(location: start, length: contentsEnd - start)
            let selected = NSIntersectionRange(contents, range)
            guard selected.length > 0 || (contents.length == 0 && NSLocationInRange(start, range)) else { continue }

            let source = string.attribute(MarkdownText.source, at: start, effectiveRange: nil) as? MarkdownSourceLine
            let block = string.attribute(MarkdownText.codeBlock, at: start, effectiveRange: nil) as? MarkdownCodeBlock
            if !first {
                let sameCodeBlock = block != nil && block === previousBlock
                result += (source?.blankLineBefore ?? false) && !sameCodeBlock ? "\n\n" : "\n"
            }
            first = false
            previousBlock = block

            var markerEnd = start
            var prefix = ""
            if contents.length > 0, block == nil {
                var marker = NSRange()
                if string.attribute(MarkdownText.listMarker, at: start, longestEffectiveRange: &marker, in: contents) != nil {
                    markerEnd = NSMaxRange(marker)
                    if selected.location <= start {
                        let symbol = characters.substring(with: marker).trimmingCharacters(in: .whitespaces)
                        // Ordered markers render as `3.`; bullets of every level as `-`, ASCII like the Markdown source.
                        prefix = indent(source) + (symbol.hasSuffix(".") ? symbol : "-") + " "
                    }
                }
            }
            let bodyStart = max(selected.location, markerEnd)
            result += prefix + text(string, NSRange(location: bodyStart, length: max(0, NSMaxRange(selected) - bodyStart)))
        }
        return result
    }

    /// Leading whitespace of the Markdown prefix, quote markers removed: the content indentation of enclosing lists.
    private static func indent(_ source: MarkdownSourceLine?) -> String {
        let structure = (source?.first ?? "").replacingOccurrences(of: "> ", with: "")
        return String(structure.prefix(while: { $0 == " " }))
    }

    private static func text(_ string: NSAttributedString, _ range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        var result = ""
        string.enumerateAttribute(.attachment, in: range) { value, range, _ in
            if let math = value as? MathAttachment {
                result += String(repeating: math.latex, count: range.length)
            } else if let table = value as? MarkdownTableAttachment {
                result += Array(repeating: table.copyText(.tabSeparated), count: range.length).joined(separator: "\n\n")
            } else {
                result += string.attributedSubstring(from: range).string
            }
        }
        return result.replacingOccurrences(of: MarkdownText.lineSeparator, with: "\n")
    }
}
