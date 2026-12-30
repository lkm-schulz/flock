import Foundation
import TerminalKit
import Testing

@Suite struct MirrorTextTests {
    @Test func fullFrameResetsScreenAndScrollbackFirst() {
        let frame = TerminalFrame(sequence: 2, columns: 30, rows: 6, isFull: true, bytes: Data("\u{1B}[1;1Hrow".utf8))
        #expect(frame.emulatorBytes == Data("\u{1B}[H\u{1B}[2J\u{1B}[3J\u{1B}[1;1Hrow".utf8))
    }

    @Test func deltaFrameKeepsBytes() {
        let frame = TerminalFrame(sequence: 3, columns: 30, rows: 6, isFull: false, bytes: Data("\u{1B}[4;1Hx".utf8))
        #expect(frame.emulatorBytes == frame.bytes)
    }

    @Test func copiedTextDropsRowPaddingPerLine() {
        #expect(TerminalText.copyable("alpha one   \nbeta two \t\n\n   \ngamma") == "alpha one\nbeta two\n\n\ngamma")
    }

    @Test func copiedTextKeepsLeadingAndInnerSpaces() {
        #expect(TerminalText.copyable("  indented  text  ") == "  indented  text")
        #expect(TerminalText.copyable("crlf  \r\nnext") == "crlf\r\nnext")
    }
}
