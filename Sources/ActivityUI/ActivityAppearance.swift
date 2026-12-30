import AppKit
import ShellKit

package struct ActivityAppearance {
    package let symbol: String
    package let tint: NSColor
    package let label: String

    /// Of a session outside the sidebar, which has no activity.
    package static var archived: ActivityAppearance {
        ActivityAppearance(symbol: "archivebox", tint: .secondaryLabelColor, label: "Archived")
    }

    private init(symbol: String, tint: NSColor, label: String) {
        self.symbol = symbol
        self.tint = tint
        self.label = label
    }

    package init(_ activity: PaneActivity) {
        (symbol, tint, label) = switch activity {
        case .waitingOnUser: ("exclamationmark.bubble.fill", .systemOrange, "Needs input")
        case .working: ("circle.dotted.circle", .systemBlue, "Working")
        case .done: ("checkmark", .systemGreen, "Done")
        case .idle: ("circle", .secondaryLabelColor, "Idle")
        case .paused: ("pause.circle", .secondaryLabelColor, "Paused")
        case .shell: ("apple.terminal", .secondaryLabelColor, "Shell")
        case .unknown: ("questionmark.circle", .secondaryLabelColor, "Unknown")
        }
    }
}
