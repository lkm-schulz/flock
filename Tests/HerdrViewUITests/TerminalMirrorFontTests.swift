import AppKit
import Foundation
@testable import HerdrViewUI
import TerminalKit
import Testing
import ThemeKit

/// A font change must not resize the SwiftTerm grid away from the Herdr pane grid; the mirror asks Herdr for the grid
/// that fits the bounds at the new cell size instead (decision 15.1).
@MainActor @Suite struct TerminalMirrorFontTests {
    private let palette = ThemePalette(
        background: RGBAColor(hex: 0x000000), foreground: RGBAColor(hex: 0xFFFFFF), accent: RGBAColor(hex: 0x3399FF)
    )

    private func frame(_ size: TerminalSize) -> TerminalFrame {
        TerminalFrame(sequence: 1, columns: size.columns, rows: size.rows, isFull: true, bytes: Data("\u{1B}[2J".utf8))
    }

    /// Natural size of a SwiftTerm grid of `grid` at `font`, measured on a bare SwiftTerm view.
    private func natural(_ grid: TerminalSize, font: FontSpec) -> CGSize {
        let reference = MirrorTerminalView(frame: .zero, font: NSFont.monospacedSystemFont(ofSize: font.size, weight: .regular))
        reference.resize(cols: grid.columns, rows: grid.rows)
        return reference.getOptimalFrameSize().size
    }

    @Test(arguments: [(12.0, 20.0), (20.0, 11.0)])
    func fontChangeKeepsPaneGridAndRefitsToBounds(from: Double, to: Double) {
        let paneGrid = TerminalSize(columns: 80, rows: 24)
        let container = TerminalMirrorContainer(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        var fitted: [TerminalSize] = []
        container.onFitGrid = { fitted.append($0) }
        container.apply(palette: palette, opacity: 1, font: FontSpec(size: from))
        container.apply(frame(paneGrid))
        container.layoutSubtreeIfNeeded()

        container.apply(palette: palette, opacity: 1, font: FontSpec(size: to))
        container.layoutSubtreeIfNeeded()

        // SwiftTerm still renders the Herdr grid until Herdr sends frames at the new size.
        let expectedNatural = natural(paneGrid, font: FontSpec(size: to))
        #expect(container.terminal.getOptimalFrameSize().size == expectedNatural)
        let cell = CGSize(
            width: expectedNatural.width / CGFloat(paneGrid.columns),
            height: expectedNatural.height / CGFloat(paneGrid.rows)
        )
        let expected = TerminalSize(columns: Int(900 / cell.width), rows: Int(500 / cell.height))
        #expect(container.fittingGrid == expected)
        #expect(fitted.last == expected)
    }
}
