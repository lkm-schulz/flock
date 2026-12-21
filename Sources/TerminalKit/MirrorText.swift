import Foundation

public extension TerminalFrame {
    /// Bytes to feed into a local emulator that mirrors the pane.
    ///
    /// A full frame starts with cursor home, ED 2 and ED 3. Herdr paints every row of a full frame with CUP and sends
    /// no ED 2 after a resize, so without the reset the emulator keeps the soft-wrap flags its own resize reflow set,
    /// and selections join the mirrored rows into one line. Herdr never scrolls the mirror, so the local scrollback
    /// holds only reflow remnants; ED 3 drops them.
    var emulatorBytes: Data {
        isFull ? Data("\u{1B}[H\u{1B}[2J\u{1B}[3J".utf8) + bytes : bytes
    }
}

/// Text taken from a mirrored terminal. Pure.
public enum TerminalText {
    /// `selection` without the spaces and tabs at the end of each line. Herdr pads every row to the grid width with
    /// spaces, which a local emulator copies as text.
    public static func copyable(_ selection: String) -> String {
        // Unicode scalars, because `Character` treats CR LF as one grapheme.
        var result = String.UnicodeScalarView()
        var blanks = String.UnicodeScalarView()
        for scalar in selection.unicodeScalars {
            switch scalar {
            case " ", "\t":
                blanks.append(scalar)
            case "\r", "\n":
                blanks.removeAll()
                result.append(scalar)
            default:
                result.append(contentsOf: blanks)
                blanks.removeAll()
                result.append(scalar)
            }
        }
        return String(result)
    }
}
