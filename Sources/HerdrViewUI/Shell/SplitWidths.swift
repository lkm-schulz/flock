import AppKit
import HerdrKit
import ShellKit
import ThemeKit

/// Narrowest widths, in points, at which the content of a split lays out without overflow.
@MainActor
enum SplitWidths {
    /// Leave room for readable status controls. The width probe measures overflow, but labels can truncate well before then.
    static let chat: Double = 480
    /// Columns a terminal split shows at least.
    static let terminalColumns = 40

    /// Terminal: `terminalColumns` cells of the terminal font of `theme`.
    static func terminal(theme: Theme) -> Double {
        let font = TerminalMirrorContainer.font(theme.codeFont)
        let cell = ("W" as NSString).size(withAttributes: [.font: font]).width
        return (Double(cell) * Double(terminalColumns)).rounded(.up)
    }

    /// Minimum width of `split`. A terminal split or a pane without a chat (`agents`) needs the terminal, plus the status
    /// strip that insets the terminal when `docked` (`SplitDock.inset`). Any other split needs the chat, also a split
    /// without a pane, which may show a chat next; the strip floats over the chat side margin. No split gets less than
    /// its toolbar section (`SplitShellController.columnMinimum`).
    static func minimum(of split: Split, snapshot: SessionSnapshot, agents: AgentSupport, theme: Theme, docked: Bool) -> Double {
        let content = split.showsTerminal(in: snapshot, agents: agents)
            ? terminal(theme: theme) + (docked ? Double(SplitDock.inset) : 0)
            : chat
        return max(content, Double(SplitShellController.columnMinimum))
    }
}
