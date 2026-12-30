import Foundation
import ShellKit
import Testing

@Suite struct SidebarRevealTests {
    private let timing = SidebarReveal.Timing(hold: 1.5, grace: 0.5, delay: 0.25)

    @Test func navigationWidensThenNarrowsAfterHold() {
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10)
        #expect(reveal.isShown && reveal.deadline == 11.5)
        reveal.advance(to: 11.4)
        #expect(reveal.isShown)
        reveal.advance(to: 11.5)
        #expect(!reveal.isShown && reveal.deadline == nil)
    }

    @Test func disabledNavigationPreservesHover() {
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10, hold: 0, workspaceOnly: true)
        #expect(!reveal.isShown && reveal.deadline == nil)
        reveal.dockHovered(true, at: 11)
        reveal.navigated(at: 11.1, hold: 0)
        reveal.advance(to: 11.25)
        #expect(reveal.isShown && !reveal.workspaceOnly && reveal.deadline == nil)
    }

    @Test func shortcutScopeAndHoldFollowTheLatestSwitch() {
        let split = UUID()
        var reveals = SplitReveals(timing: timing)
        reveals.navigated(split, at: 10, hold: 3, workspaceOnly: true)
        #expect(reveals.workspaceOnly(split) && reveals.deadline == 13)
        reveals.navigated(split, at: 11, hold: 0.5)
        #expect(!reveals.workspaceOnly(split) && reveals.deadline == 11.5)
        reveals.advance(to: 11.5)
        #expect(!reveals.isShown(split))
        reveals.navigated(split, at: 12, workspaceOnly: true)
        reveals.dockHovered(split, true, at: 12.1)
        #expect(!reveals.workspaceOnly(split) && reveals.deadline == nil)
        reveals.navigated(split, at: 13, workspaceOnly: true)
        #expect(!reveals.workspaceOnly(split) && reveals.deadline == nil)
        reveals.dockHovered(split, false, at: 14)
        #expect(reveals.deadline == 14.5)
    }

    @Test func repeatedNavigationExtendsHold() {
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10)
        reveal.navigated(at: 11)
        reveal.advance(to: 11.5)
        #expect(reveal.isShown && reveal.deadline == 12.5)
    }

    @Test func pointerRestingOnDockWidensAfterDelay() {
        var reveal = SidebarReveal(timing: timing)
        reveal.dockHovered(true, at: 10)
        #expect(!reveal.isShown && reveal.deadline == 10.25)
        reveal.advance(to: 10.2)
        #expect(!reveal.isShown)
        reveal.advance(to: 10.25)
        #expect(reveal.isShown && reveal.deadline == nil)
        reveal.dockHovered(false, at: 12)
        #expect(reveal.isShown && reveal.deadline == 12.5)
        reveal.advance(to: 12.5)
        #expect(!reveal.isShown && reveal.deadline == nil)
    }

    @Test func pointerPassingOverDockLeavesItNarrow() {
        var reveal = SidebarReveal(timing: timing)
        reveal.dockHovered(true, at: 10)
        reveal.dockHovered(false, at: 10.1)
        #expect(reveal.deadline == nil)
        reveal.advance(to: 11)
        #expect(!reveal.isShown)
    }

    @Test func pointerInDockHoldsNavigationUntilLeavingPlusGrace() {
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10)
        reveal.dockHovered(true, at: 10.5)
        #expect(reveal.deadline == nil)
        reveal.navigated(at: 20)
        #expect(reveal.isShown && reveal.deadline == nil)
        reveal.dockHovered(false, at: 30)
        #expect(reveal.deadline == 30.5)
        // Entering again within the grace keeps the dock wide.
        reveal.dockHovered(true, at: 30.2)
        reveal.advance(to: 31)
        #expect(reveal.isShown && reveal.deadline == nil)
    }

    @Test func navigationDuringHoverDelayWidensAtOnce() {
        var reveal = SidebarReveal(timing: timing)
        reveal.dockHovered(true, at: 10)
        reveal.navigated(at: 10.1)
        #expect(reveal.isShown && reveal.deadline == nil)
    }

    @Test func choosingPaneUnderPointerKeepsDockWideUntilLeavingPlusGrace() {
        var reveal = SidebarReveal(timing: timing)
        reveal.dockHovered(true, at: 10)
        reveal.advance(to: 10.25)
        reveal.chosePane(at: 11)
        #expect(reveal.isShown && reveal.deadline == nil)
        reveal.advance(to: 20)
        #expect(reveal.isShown)
        reveal.dockHovered(false, at: 20)
        #expect(reveal.deadline == 20.5)
        reveal.advance(to: 20.5)
        #expect(!reveal.isShown && reveal.deadline == nil)
    }

    @Test func choosingPaneAfterNavigationUnderPointerCancelsNothing() {
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10)
        reveal.dockHovered(true, at: 10.5)
        reveal.chosePane(at: 11)
        #expect(reveal.isShown && reveal.deadline == nil)
    }

    @Test func choosingPaneWithoutPointerNarrowsAtOnce() {
        // An accessibility action chooses a pane without the pointer on the dock.
        var reveal = SidebarReveal(timing: timing)
        reveal.navigated(at: 10)
        reveal.chosePane(at: 10.5)
        #expect(!reveal.isShown && reveal.deadline == nil)
    }

    @Test func dismissForgetsThePointer() {
        var reveal = SidebarReveal(timing: timing)
        reveal.dockHovered(true, at: 10)
        reveal.advance(to: 10.25)
        reveal.dismiss()
        #expect(!reveal.isShown && reveal.deadline == nil)
        // No exit event follows a dismissal under the pointer; the next navigation narrows on its own.
        reveal.navigated(at: 20)
        #expect(reveal.deadline == 21.5)
    }

    @Test func modeFollowsToggleSettingAndSplitView() {
        #expect(SidebarMode(collapsed: false, preference: .dock) == .expanded)
        #expect(SidebarMode(collapsed: true, preference: .dock) == .dock)
        #expect(SidebarMode(collapsed: true, preference: .hidden) == .hidden)
        #expect(SidebarMode.expanded.toggled(.dock) == .dock)
        #expect(SidebarMode.dock.toggled(.dock) == .expanded)
        #expect(SidebarMode.expanded.toggled(.hidden) == .hidden)
        #expect(SidebarMode.dock.adopting(.hidden) == .hidden)
        #expect(SidebarMode.hidden.adopting(.dock) == .dock)
        #expect(SidebarMode.expanded.adopting(.hidden) == .expanded)
        // The split view toolbar button hides the column of an expanded sidebar and shows the column for a dock.
        #expect(SidebarMode.expanded.columnRequested(hidesColumn: true, preference: .dock) == .dock)
        #expect(SidebarMode.dock.columnRequested(hidesColumn: false, preference: .dock) == .expanded)
        #expect(SidebarMode.dock.columnRequested(hidesColumn: true, preference: .dock) == .dock)
        #expect(SidebarMode.expanded.columnRequested(hidesColumn: false, preference: .dock) == .expanded)
        #expect(SidebarMode.expanded.columnRequested(hidesColumn: true, preference: .hidden) == .hidden)
        #expect(SidebarMode.hidden.columnRequested(hidesColumn: false, preference: .hidden) == .expanded)
        // The stored setting value predates the dock.
        #expect(CollapsedSidebar(rawValue: "rail") == .dock)
    }

    @Test func openingDockClosesTheOther() {
        let (a, b) = (UUID(), UUID())
        var reveals = SplitReveals(timing: timing)
        reveals.navigated(a, at: 10)
        #expect(reveals.isShown(a) && !reveals.isShown(b) && reveals.deadline == 11.5)
        reveals.dockHovered(b, true, at: 10.5)
        // Hovering b only schedules its opening; a stays open until b opens.
        #expect(reveals.isShown(a) && reveals.deadline == 10.75)
        reveals.advance(to: 10.75)
        #expect(!reveals.isShown(a) && reveals.isShown(b) && reveals.deadline == nil)
    }

    @Test func splitDocksKeepTheirOwnTimers() {
        let (a, b) = (UUID(), UUID())
        var reveals = SplitReveals(timing: timing)
        reveals.dockHovered(a, true, at: 10)
        reveals.advance(to: 10.25)
        reveals.dockHovered(b, true, at: 11)
        reveals.dockHovered(b, false, at: 11.1)
        // The pointer passed over b: a stays open under its own hover state.
        reveals.advance(to: 20)
        #expect(reveals.isShown(a) && !reveals.isShown(b) && reveals.deadline == nil)
        reveals.chosePane(in: a, at: 20)
        reveals.dockHovered(a, false, at: 21)
        reveals.advance(to: 21.5)
        #expect(!reveals.isShown(a))
    }

    @Test func closedSplitsAreForgotten() {
        let (a, b) = (UUID(), UUID())
        var reveals = SplitReveals(timing: timing)
        reveals.navigated(a, at: 10)
        reveals.retain([b])
        #expect(!reveals.isShown(a) && reveals.deadline == nil)
        reveals.navigated(b, at: 10)
        reveals.dismiss()
        #expect(!reveals.isShown(b) && reveals.deadline == nil)
    }
}
