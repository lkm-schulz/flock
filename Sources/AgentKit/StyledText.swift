import Foundation

/// Text with terminal styles, read from text with ANSI escape sequences, such as the output of a local slash command
/// (`/context` colors its usage grid). Pure.
///
/// Contract:
/// - `init(ansi:)` interprets SGR sequences (`ESC [ ... m`): bold, dim, italic, underline, foreground color (palette
///   and 24-bit) and their resets; background colors are ignored. Other CSI sequences, OSC sequences and lone escapes
///   are dropped.
/// - `spans` hold the text in order; adjacent spans differ in style; no span is empty. `plain` is their text joined.
public struct StyledText: Sendable, Hashable, Codable {
    public struct Style: Sendable, Hashable, Codable {
        public var bold = false
        public var dim = false
        public var italic = false
        public var underline = false
        public var foreground: TerminalColor?

        public init(bold: Bool = false, dim: Bool = false, italic: Bool = false, underline: Bool = false, foreground: TerminalColor? = nil) {
            self.bold = bold
            self.dim = dim
            self.italic = italic
            self.underline = underline
            self.foreground = foreground
        }
    }

    public struct Span: Sendable, Hashable, Codable {
        public var text: String
        public var style: Style

        public init(_ text: String, style: Style = Style()) {
            self.text = text
            self.style = style
        }
    }

    public private(set) var spans: [Span] = []

    public var plain: String { spans.map(\.text).joined() }

    public init(spans: [Span]) {
        for span in spans { append(span.text, style: span.style) }
    }

    public init(ansi text: String) {
        var style = Style()
        var pending = ""
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\u{1B}" else {
                pending.unicodeScalars.append(scalar)
                continue
            }
            switch scalars.next() {
            case "[":
                var parameters = ""
                var final: Unicode.Scalar?
                while let next = scalars.next() {
                    // CSI final bytes are 0x40-0x7E; parameter and intermediate bytes lie below.
                    if (0x40...0x7E).contains(next.value) {
                        final = next
                        break
                    }
                    parameters.unicodeScalars.append(next)
                }
                guard final == "m" else { continue }
                append(pending, style: style)
                pending = ""
                style.apply(sgr: parameters)
            case "]":
                // OSC runs to BEL or ST (`ESC \`).
                while let next = scalars.next(), next != "\u{07}" {
                    if next == "\u{1B}" {
                        _ = scalars.next()
                        break
                    }
                }
            default:
                break
            }
        }
        append(pending, style: style)
    }

    private mutating func append(_ text: String, style: Style) {
        guard !text.isEmpty else { return }
        if spans.last?.style == style {
            spans[spans.count - 1].text += text
        } else {
            spans.append(Span(text, style: style))
        }
    }
}

/// A terminal foreground color: an entry of the 256-color palette (0-15 the theme colors of the terminal), or 24-bit RGB.
public enum TerminalColor: Sendable, Hashable, Codable {
    case palette(Int)
    case rgb(red: Int, green: Int, blue: Int)
}

private extension StyledText.Style {
    mutating func apply(sgr parameters: String) {
        let codes = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var index = 0
        while index < codes.count {
            let code = codes[index]
            switch code {
            case 0: self = Self()
            case 1: bold = true
            case 2: dim = true
            case 3: italic = true
            case 4: underline = true
            case 22: bold = false; dim = false
            case 23: italic = false
            case 24: underline = false
            case 30...37: foreground = .palette(code - 30)
            case 39: foreground = nil
            case 90...97: foreground = .palette(code - 90 + 8)
            case 38, 48, 58:
                // Extended colors carry their own arguments: 38;5;n and 38;2;r;g;b.
                let mode = index + 1 < codes.count ? codes[index + 1] : 0
                if mode == 5, index + 2 < codes.count {
                    if code == 38 { foreground = .palette(codes[index + 2]) }
                    index += 2
                } else if mode == 2, index + 4 < codes.count {
                    if code == 38 { foreground = .rgb(red: codes[index + 2], green: codes[index + 3], blue: codes[index + 4]) }
                    index += 4
                } else {
                    index = codes.count
                }
            default: break
            }
            index += 1
        }
    }
}
