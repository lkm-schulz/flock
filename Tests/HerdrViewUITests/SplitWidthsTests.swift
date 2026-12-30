import HerdrKit
@testable import HerdrViewUI
import ShellKit
import TestSupport
import ThemeKit
import Testing

/// Minimum split widths: chat for a pane with a chat in chat mode, an empty split or a closed pane; the terminal width, plus
/// the strip inset while docked, for a terminal split or a pane without a chat; never below the toolbar section.
@MainActor struct SplitWidthsTests {
    private let snapshot = Fixtures.snapshot
    private let shell = PaneID(rawValue: "w1:p1")
    private let claude = PaneID(rawValue: "w1:p2")

    private func minimum(_ split: Split, docked: Bool = false) -> Double {
        SplitWidths.minimum(of: split, snapshot: snapshot, agents: AgentSupport(chatKinds: ["claude"]), theme: .system, docked: docked)
    }

    @Test func chatNeedsTheChatWidthWithOrWithoutStrip() {
        #expect(minimum(Split(pane: claude, mode: .chat)) == SplitWidths.chat)
        #expect(minimum(Split(pane: claude, mode: .chat), docked: true) == SplitWidths.chat)
    }

    @Test func splitWithoutShownPaneCountsAsChat() {
        #expect(minimum(Split(pane: nil)) == SplitWidths.chat)
        #expect(minimum(Split(pane: "w9:p9", mode: .terminal)) == SplitWidths.chat)
    }

    @Test func terminalAddsTheStripWhileDocked() {
        let terminal = max(SplitWidths.terminal(theme: .system), Double(SplitShellController.columnMinimum))
        #expect(minimum(Split(pane: shell, mode: .chat)) == terminal)
        #expect(minimum(Split(pane: claude, mode: .terminal)) == terminal)
        let docked = max(
            SplitWidths.terminal(theme: .system) + Double(SplitDock.inset), Double(SplitShellController.columnMinimum)
        )
        #expect(minimum(Split(pane: shell, mode: .chat), docked: true) == docked)
    }

}
