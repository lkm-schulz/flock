import AppKit
import ShellKit

package struct ActivityAppearance {
    package let symbol: String
    package let tint: NSColor
    package let label: String

    package init(_ activity: PaneActivity) {
        (symbol, tint, label) = switch activity {
        case .waitingOnUser: ("exclamationmark.bubble.fill", .systemOrange, "Needs input")
        case .working: ("circle.dotted.circle", .systemBlue, "Working")
        case .done: ("checkmark", .systemGreen, "Done")
        case .idle: ("circle", .secondaryLabelColor, "Idle")
        case .shell: ("apple.terminal", .secondaryLabelColor, "Shell")
        case .unknown: ("questionmark.circle", .secondaryLabelColor, "Unknown")
        }
    }
}
