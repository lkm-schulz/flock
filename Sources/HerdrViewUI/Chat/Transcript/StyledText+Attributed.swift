import AgentKit
import SwiftUI

extension StyledText {
    /// Spans as `Text` attributes: bold and italic as presentation intents, so the font of the `Text` stays; dim as
    /// reduced opacity of the span color.
    var attributed: AttributedString {
        var result = AttributedString()
        for span in spans {
            var part = AttributedString(span.text)
            var intent: InlinePresentationIntent = []
            if span.style.bold { intent.insert(.stronglyEmphasized) }
            if span.style.italic { intent.insert(.emphasized) }
            if !intent.isEmpty { part.inlinePresentationIntent = intent }
            if span.style.underline { part.underlineStyle = .single }
            let color = span.style.foreground.map(Color.init(terminal:))
            if span.style.dim {
                part.foregroundColor = (color ?? .primary).opacity(0.6)
            } else if let color {
                part.foregroundColor = color
            }
            result += part
        }
        return result
    }
}

extension Color {
    /// Palette entries 0-15 as system colors, which adapt to light and dark mode; 16-255 as the xterm color cube and
    /// gray ramp.
    init(terminal color: TerminalColor) {
        switch color {
        case let .rgb(red, green, blue):
            self.init(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
        case let .palette(index) where index < 16:
            let system: [Color] = [.black, .red, .green, .yellow, .blue, .purple, .cyan, .gray]
            self = index < 8 ? system[max(index, 0)] : index == 15 ? .white : index == 8 ? .secondary : system[index - 8]
        case let .palette(index) where index < 232:
            let cube = index - 16
            let level = { (step: Int) in step == 0 ? 0 : Double(55 + step * 40) / 255 }
            self.init(red: level(cube / 36), green: level(cube / 6 % 6), blue: level(cube % 6))
        case let .palette(index):
            self.init(white: Double(8 + (min(index, 255) - 232) * 10) / 255)
        }
    }
}
