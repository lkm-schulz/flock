import AppKit
import SwiftUI

extension CodeHighlighter.Kind {
    /// Token color on a light or dark background.
    func color(dark: Bool) -> NSColor {
        let (light, darkColor): (NSColor, NSColor) = switch self {
        case .comment: (NSColor(white: 0.45, alpha: 1), NSColor(white: 0.55, alpha: 1))
        case .string: (NSColor(srgbRed: 0.77, green: 0.10, blue: 0.09, alpha: 1), NSColor(srgbRed: 0.99, green: 0.42, blue: 0.36, alpha: 1))
        case .number: (NSColor(srgbRed: 0.11, green: 0.00, blue: 0.81, alpha: 1), NSColor(srgbRed: 0.82, green: 0.75, blue: 0.41, alpha: 1))
        case .keyword: (NSColor(srgbRed: 0.61, green: 0.14, blue: 0.58, alpha: 1), NSColor(srgbRed: 0.99, green: 0.37, blue: 0.64, alpha: 1))
        case .type: (NSColor(srgbRed: 0.04, green: 0.31, blue: 0.47, alpha: 1), NSColor(srgbRed: 0.36, green: 0.85, blue: 1.00, alpha: 1))
        case .inserted: (NSColor(srgbRed: 0.10, green: 0.50, blue: 0.20, alpha: 1), NSColor(srgbRed: 0.40, green: 0.80, blue: 0.45, alpha: 1))
        case .deleted: (NSColor(srgbRed: 0.75, green: 0.15, blue: 0.15, alpha: 1), NSColor(srgbRed: 0.95, green: 0.45, blue: 0.45, alpha: 1))
        }
        return dark ? darkColor : light
    }
}

extension Color {
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static let codeBlock = dynamic(light: NSColor(white: 0, alpha: 0.035), dark: NSColor(white: 1, alpha: 0.06))
}
