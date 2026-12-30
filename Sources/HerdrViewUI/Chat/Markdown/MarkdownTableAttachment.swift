import AppKit
import SwiftUI

/// Table with each cell as text for a text view, plus its source for copying.
struct MarkdownTable {
    var alignments: [MarkdownBlock.ColumnAlignment]
    var header: [MarkdownTextContent]
    var rows: [[MarkdownTextContent]]
    var source: MarkdownTableText
}

/// Table inside the flowing text of a message: one attachment character in a paragraph of its own, so a selection runs
/// through the table like through a code block. The attachment reserves the space and draws nothing; the text view
/// places a `MarkdownTableView` over it, as it places code block copy buttons. TextKit 2 attachment view providers
/// load their view only after the selection changes, so a table would stay blank until the first click.
///
/// - The attachment takes the width of its paragraph (container width minus head indent); columns share it equally.
///   An unbounded container (measuring the unwrapped size) gives the natural width of the table.
/// - The bottom of the table sits on the descent line of the attachment font, so the line is exactly as high as the
///   table.
/// - Copying a selection containing the attachment writes `copyText(_:)`.
final class MarkdownTableAttachment: NSTextAttachment {
    let table: MarkdownTable
    let placementSecondary: Bool
    private let descender: CGFloat

    @MainActor
    init(table: MarkdownTable, secondary: Bool, font: NSFont) {
        self.table = table
        placementSecondary = secondary
        descender = font.descender
        super.init(data: nil, ofType: nil)
        allowsTextAttachmentView = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not coded") }

    @MainActor
    func copyText(_ format: TableCopyFormat) -> String { table.source.text(format) }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?,
        proposedLineFragment: CGRect, position: CGPoint
    ) -> CGRect {
        let indent = (attributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
        let available = (textContainer?.size.width ?? proposedLineFragment.width) - indent
        let table = table, descender = descender
        return MainActor.assumeIsolated {
            let width = available < MarkdownTableLayout.unbounded ? available : MarkdownTableLayout.naturalWidth(table)
            let height = MarkdownTableLayout(table: table, width: width).height
            return CGRect(x: 0, y: descender, width: width, height: height)
        }
    }

    override func image(
        for bounds: CGRect, attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> NSImage? {
        // Without an image AppKit draws a document icon.
        NSImage(size: bounds.size)
    }
}

/// Column widths, row heights and frames of a `MarkdownTable` at one width.
@MainActor
struct MarkdownTableLayout {
    static let cellPadding = CGSize(width: 10, height: 5)
    static let dividerHeight: CGFloat = 1
    static let cornerRadius: CGFloat = 6
    /// Container widths from this one up stand for an unbounded width.
    static let unbounded: CGFloat = 100_000

    let columns: Int
    let columnWidth: CGFloat
    /// Header first (when present), then the body rows: top edge and height of each row.
    let rows: [(y: CGFloat, height: CGFloat)]
    let height: CGFloat

    init(table: MarkdownTable, width: CGFloat) {
        let all = Self.allRows(table)
        columns = max(1, table.alignments.count, all.map(\.count).max() ?? 0)
        columnWidth = width / CGFloat(columns)
        let textWidth = max(1, columnWidth - 2 * Self.cellPadding.width)
        var y: CGFloat = 0
        var rows: [(CGFloat, CGFloat)] = []
        for (index, cells) in all.enumerated() {
            if index > 0 { y += Self.dividerHeight }
            let text = cells.map { $0.size(width: textWidth).height }.max() ?? 0
            let height = ceil(text + 2 * Self.cellPadding.height)
            rows.append((y, height))
            y += height
        }
        self.rows = rows
        height = y
    }

    static func allRows(_ table: MarkdownTable) -> [[MarkdownTextContent]] {
        table.header.isEmpty ? table.rows : [table.header] + table.rows
    }

    /// Width at which no cell wraps, with equal columns as wide as the widest cell.
    static func naturalWidth(_ table: MarkdownTable) -> CGFloat {
        let all = allRows(table)
        let columns = max(1, table.alignments.count, all.map(\.count).max() ?? 0)
        let widest = all.flatMap { $0 }.map { $0.size(width: nil).width }.max() ?? 0
        return CGFloat(columns) * (widest + 2 * cellPadding.width)
    }
}

/// Grid of cell text views of a `MarkdownTableAttachment`: header row semibold (from the cell text), alternate body
/// rows striped, dividers between rows, rounded border.
///
/// Cells are `MarkdownNSTextView`s with the colors and link action of the text view holding the table, so text inside
/// one cell is selectable and links open. Clicks between cells reach the holding text view, which selects the table as
/// a whole.
final class MarkdownTableView: NSView {
    private let table: MarkdownTable
    private var cells: [[MarkdownNSTextView]] = []

    func markMatches(_ mark: FindHighlight?, occurrence: inout Int) {
        for cell in cells.joined() { cell.markMatches(mark, occurrence: &occurrence) }
    }

    private let palette: MarkdownPalette

    var linkContext: MarkdownLinkContext? {
        didSet { cells.joined().forEach { $0.linkContext = linkContext } }
    }

    init(table: MarkdownTable, palette: MarkdownPalette) {
        self.table = table
        self.palette = palette
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = MarkdownTableLayout.cornerRadius
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = palette.separator.cgColor
        cells = MarkdownTableLayout.allRows(table).map { row in
            row.map { content in
                let view = MarkdownNSTextView()
                view.show(content, palette: palette)
                addSubview(view)
                return view
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not coded") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true; needsDisplay = true }
    }

    override func layout() {
        super.layout()
        let layout = MarkdownTableLayout(table: table, width: bounds.width)
        let padding = MarkdownTableLayout.cellPadding
        let textWidth = max(1, layout.columnWidth - 2 * padding.width)
        let alignments = table.alignments
        let contents = MarkdownTableLayout.allRows(table)
        for (rowIndex, row) in cells.enumerated() where rowIndex < layout.rows.count {
            let frame = layout.rows[rowIndex]
            for (column, view) in row.enumerated() {
                let size = contents[rowIndex][column].size(width: textWidth)
                let alignment = column < alignments.count ? alignments[column] : .leading
                let cellX = CGFloat(column) * layout.columnWidth + padding.width
                let x = switch alignment {
                case .leading: cellX
                case .center: cellX + (textWidth - size.width) / 2
                case .trailing: cellX + textWidth - size.width
                }
                view.frame = CGRect(
                    x: x.rounded(), y: (frame.y + (frame.height - size.height) / 2).rounded(), width: size.width,
                    height: size.height
                )
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let layout = MarkdownTableLayout(table: table, width: bounds.width)
        let primary = palette.primary
        let hasHeader = !table.header.isEmpty
        for (index, row) in layout.rows.enumerated() {
            let bodyIndex = hasHeader ? index - 1 : index
            if bodyIndex >= 0, bodyIndex % 2 == 1 {
                primary.withAlphaComponent(0.03).setFill()
                CGRect(x: 0, y: row.y, width: bounds.width, height: row.height).fill()
            }
            guard index > 0 else { continue }
            // The divider below the header is full strength; dividers between body rows are lighter.
            let isHeaderDivider = hasHeader && index == 1
            let separator = palette.separator
            separator.withAlphaComponent(separator.alphaComponent * (isHeaderDivider ? 1 : 0.5)).setFill()
            CGRect(x: 0, y: row.y - MarkdownTableLayout.dividerHeight, width: bounds.width, height: MarkdownTableLayout.dividerHeight)
                .fill(using: .sourceOver)
        }
    }
}
