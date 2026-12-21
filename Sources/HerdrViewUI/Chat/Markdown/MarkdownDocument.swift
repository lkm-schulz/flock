import Foundation

/// Block structure of a chat message, parsed with Foundation's GitHub-flavoured Markdown parser.
///
/// Inline content stays an `AttributedString` with Foundation inline attributes (`inlinePresentationIntent`, `link`)
/// and the math placeholders of `MarkdownPreprocessor`; `inlineMath` resolves them.
struct MarkdownDocument: Hashable {
    var blocks: [MarkdownBlock]
    var inlineMath: [String]

    init(blocks: [MarkdownBlock], inlineMath: [String] = []) {
        self.blocks = blocks
        self.inlineMath = inlineMath
    }

    /// Never fails: Markdown Foundation cannot parse becomes one paragraph of source text.
    init(markdown: String) {
        let pre = MarkdownPreprocessor.rewrite(markdown)
        inlineMath = pre.inlineMath
        guard let parsed = try? AttributedString(
            markdown: pre.markdown, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full)
        ) else {
            blocks = [.paragraph(AttributedString(markdown))]
            return
        }
        let runs = parsed.runs.map { run in
            Run(range: run.range, components: (run.presentationIntent?.components ?? []).reversed())
        }
        blocks = Self.blocks(in: parsed, runs: runs[...], depth: 0)
    }

    private struct Run {
        var range: Range<AttributedString.Index>
        /// Outermost first.
        var components: [PresentationIntent.IntentType]
    }

    /// Consecutive runs sharing the intent at `depth`, with that intent.
    private static func groups(_ runs: ArraySlice<Run>, depth: Int) -> [(PresentationIntent.IntentType, ArraySlice<Run>)] {
        var result: [(PresentationIntent.IntentType, ArraySlice<Run>)] = []
        var start = runs.startIndex
        while start < runs.endIndex {
            guard depth < runs[start].components.count else {
                start += 1
                continue
            }
            let intent = runs[start].components[depth]
            var end = start + 1
            while end < runs.endIndex, depth < runs[end].components.count,
                  runs[end].components[depth].identity == intent.identity {
                end += 1
            }
            result.append((intent, runs[start ..< end]))
            start = end
        }
        return result
    }

    private static func blocks(in text: AttributedString, runs: ArraySlice<Run>, depth: Int) -> [MarkdownBlock] {
        groups(runs, depth: depth).map { intent, group in
            switch intent.kind {
            case let .header(level):
                return .heading(level: level, inline(text, group))
            case let .codeBlock(language):
                var source = String(inline(text, group).characters)
                if source.hasSuffix("\n") { source.removeLast() }
                return .code(language: language.flatMap { $0.isEmpty ? nil : $0.lowercased() }, source: source)
            case .blockQuote:
                return .quote(blocks(in: text, runs: group, depth: depth + 1))
            case .orderedList, .unorderedList:
                let items = groups(group, depth: depth + 1).map { item, itemRuns in
                    var ordinal = 1
                    if case let .listItem(value) = item.kind { ordinal = value }
                    return MarkdownBlock.ListItem(ordinal: ordinal, blocks: blocks(in: text, runs: itemRuns, depth: depth + 2))
                }
                if case .orderedList = intent.kind { return .list(ordered: true, items: items) }
                return .list(ordered: false, items: items)
            case let .table(columns):
                var header: [AttributedString] = []
                var rows: [[AttributedString]] = []
                for (row, rowRuns) in groups(group, depth: depth + 1) {
                    var cells = [AttributedString](repeating: AttributedString(), count: columns.count)
                    for (cell, cellRuns) in groups(rowRuns, depth: depth + 2) {
                        guard case let .tableCell(column) = cell.kind, column < cells.count else { continue }
                        cells[column] = inline(text, cellRuns)
                    }
                    if case .tableHeaderRow = row.kind { header = cells } else { rows.append(cells) }
                }
                return .table(alignments: columns.map(MarkdownBlock.ColumnAlignment.init), header: header, rows: rows)
            case .thematicBreak:
                return .rule
            default:
                return .paragraph(inline(text, group))
            }
        }
    }

    private static func inline(_ text: AttributedString, _ runs: ArraySlice<Run>) -> AttributedString {
        guard let first = runs.first, let last = runs.last else { return AttributedString() }
        var result = AttributedString(text[first.range.lowerBound ..< last.range.upperBound])
        result.presentationIntent = nil
        return result
    }
}

indirect enum MarkdownBlock: Hashable {
    enum ColumnAlignment: Hashable {
        case leading, center, trailing

        init(_ column: PresentationIntent.TableColumn) {
            switch column.alignment {
            case .center: self = .center
            case .right: self = .trailing
            default: self = .leading
            }
        }
    }

    struct ListItem: Hashable {
        var ordinal: Int
        var blocks: [MarkdownBlock]
    }

    case paragraph(AttributedString)
    case heading(level: Int, AttributedString)
    /// `language` lowercased; `math` holds display LaTeX, `mermaid` a diagram.
    case code(language: String?, source: String)
    case quote([MarkdownBlock])
    case list(ordered: Bool, items: [ListItem])
    case table(alignments: [ColumnAlignment], header: [AttributedString], rows: [[AttributedString]])
    case rule
}
