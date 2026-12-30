import Foundation

/// Pasteboard format of a table copied from rendered Markdown (Settings › Appearance › Copy Tables As).
enum TableCopyFormat: String, CaseIterable {
    /// Markdown table source; cells keep inline code, emphasis, links and math.
    case markdown
    /// One line per row, cells separated by tabs, plain text; pastes into spreadsheets as cells.
    case tabSeparated

    var title: String {
        switch self {
        case .markdown: "Markdown"
        case .tabSeparated: "Tab-separated text"
        }
    }

    /// Current setting from `UserDefaults.standard`; Markdown when unset.
    static var current: TableCopyFormat {
        UserDefaults.standard.string(forKey: PreferenceKey.tableCopyFormat).flatMap(TableCopyFormat.init) ?? .markdown
    }
}

/// Text of a parsed Markdown table for the pasteboard.
///
/// Cells are inline Markdown as `MarkdownDocument` parses it, with math placeholders that `inlineMath` resolves.
/// A row shorter than the header is padded with empty cells.
struct MarkdownTableText {
    var alignments: [MarkdownBlock.ColumnAlignment]
    var header: [AttributedString]
    var rows: [[AttributedString]]
    var inlineMath: [String] = []

    func text(_ format: TableCopyFormat) -> String {
        let columns = max(alignments.count, header.count, rows.map(\.count).max() ?? 0)
        func padded(_ cells: [String]) -> [String] { cells + Array(repeating: "", count: max(0, columns - cells.count)) }
        switch format {
        case .markdown:
            let line = { (cells: [String]) in "| " + padded(cells).joined(separator: " | ") + " |" }
            let delimiter = (0 ..< columns).map { column in
                switch column < alignments.count ? alignments[column] : .leading {
                case .leading: "---"
                case .center: ":-:"
                case .trailing: "--:"
                }
            }
            let body = rows.map { line($0.map(markdown)) }
            return ([line(header.map(markdown)), "|" + delimiter.joined(separator: "|") + "|"] + body).joined(separator: "\n")
        case .tabSeparated:
            let all = header.isEmpty ? rows : [header] + rows
            return all.map { padded($0.map(plain)).joined(separator: "\t") }.joined(separator: "\n")
        }
    }

    /// Cell as inline Markdown; pipes escaped, line breaks as spaces.
    private func markdown(_ cell: AttributedString) -> String {
        let runs = cell.runs.map { run in
            MarkdownInlineRun(
                text: withMath(String(cell[run.range].characters), wrap: { "$\($0)$" }),
                intent: run.inlinePresentationIntent ?? [], link: run.link
            )
        }
        return oneLine(MarkdownInlineWriter.markdown(runs)).replacingOccurrences(of: "|", with: "\\|")
    }

    /// Cell as plain text; tabs and line breaks as spaces.
    private func plain(_ cell: AttributedString) -> String {
        oneLine(withMath(String(cell.characters), wrap: { "$\($0)$" })).replacingOccurrences(of: "\t", with: " ")
    }

    private func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// `text` with math placeholders replaced by `wrap(latex)`.
    private func withMath(_ text: String, wrap: (String) -> String) -> String {
        guard !inlineMath.isEmpty, text.contains(MarkdownPreprocessor.placeholderStart) else { return text }
        var result = ""
        var rest = Substring(text)
        while let start = rest.firstIndex(of: MarkdownPreprocessor.placeholderStart),
              let end = rest[start...].firstIndex(of: MarkdownPreprocessor.placeholderEnd) {
            result += rest[..<start]
            if let index = Int(rest[rest.index(after: start) ..< end]), inlineMath.indices.contains(index) {
                result += wrap(inlineMath[index])
            }
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }
}
