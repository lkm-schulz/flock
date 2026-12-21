import AppKit
import Foundation
@testable import HerdrViewUI
import TerminalKit
import Testing

/// Frames as Herdr 0.9.5 sends them (captured from `herdr terminal session control`): every row padded to the grid
/// width and placed with CUP. The full frame after a resize carries no ED 2.
@MainActor @Suite struct TerminalMirrorCopyTests {
    private func row(_ number: Int, _ text: String, _ columns: Int) -> String {
        "\u{1B}[\(number);1H" + text + String(repeating: " ", count: columns - text.count)
    }

    private func frame(_ sequence: UInt64, _ columns: Int, _ lines: [String], clear: Bool) -> TerminalFrame {
        var text = "\u{1B}[?2026h\u{1B}[?25l" + (clear ? "\u{1B}[2J" : "") + "\u{1B}[0;39;49m"
        for (index, line) in lines.enumerated() { text += row(index + 1, line, columns) }
        text += "\u{1B}[0m\u{1B}[?2026l"
        return TerminalFrame(sequence: sequence, columns: columns, rows: lines.count, isFull: true, bytes: Data(text.utf8))
    }

    @Test(arguments: [[50, 30], [50, 80], [50, 30, 50]])
    func selectionKeepsLineBreaksAfterResize(widths: [Int]) {
        let lines = ["alpha one", "beta two", "gamma three", "", ""]
        let container = TerminalMirrorContainer()
        for (index, width) in widths.enumerated() {
            container.apply(frame(UInt64(index + 1), width, lines, clear: index == 0))
        }
        container.terminal.selectAll(nil)
        let copied = TerminalText.copyable(container.terminal.getSelection() ?? "")
        #expect(copied.trimmingCharacters(in: .newlines) == "alpha one\nbeta two\ngamma three")
    }
}
