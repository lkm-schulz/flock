import CoreGraphics
import HerdrKit
import ShellKit
import Testing

@Suite struct SplitFittingTests {
    /// Chat splits need 440 points, terminal splits 320.
    private let minimum: (Split) -> Double = { $0.mode == .chat ? 440 : 320 }

    private func layout(_ modes: [SplitMode]) -> SplitLayout {
        var layout = SplitLayout(columns: modes.enumerated().map { (PaneID(rawValue: "w1:p\($0.offset)"), $0.element) })
        layout.focus(layout.splits[0].id)
        return layout
    }

    @Test func minimumWidthSumsVisibleSplitsAndDividers() {
        var layout = layout([.chat, .terminal, .chat])
        #expect(layout.minimumWidth(divider: 1, minimum: minimum) == 440 + 320 + 440 + 2)
        layout.toggleZoom()
        #expect(layout.minimumWidth(divider: 1, minimum: minimum) == 440)
    }

    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

    @Test func windowWideEnoughFits() {
        #expect(WindowGrowth(frame: CGRect(x: 100, y: 0, width: 1200, height: 800), width: 1200, visible: screen) == .fits)
    }

    @Test func windowGrowsToTheRight() {
        let growth = WindowGrowth(frame: CGRect(x: 100, y: 50, width: 1000, height: 800), width: 1300, visible: screen)
        #expect(growth == .grow(to: CGRect(x: 100, y: 50, width: 1300, height: 800)))
    }

    @Test func windowGrowsLeftWhenTheRightEdgeHasNoRoom() {
        let growth = WindowGrowth(frame: CGRect(x: 400, y: 50, width: 1000, height: 800), width: 1300, visible: screen)
        #expect(growth == .grow(to: CGRect(x: 212, y: 50, width: 1300, height: 800)))
    }

    @Test func windowPartlyOffScreenMovesInside() {
        let growth = WindowGrowth(frame: CGRect(x: -80, y: 50, width: 1000, height: 800), width: 1100, visible: screen)
        #expect(growth == .grow(to: CGRect(x: 0, y: 50, width: 1100, height: 800)))
    }

    @Test func screenTooNarrowHasNoRoomAndWidestFillsTheScreen() {
        let growth = WindowGrowth(frame: CGRect(x: 100, y: 50, width: 1000, height: 800), width: 1600, visible: screen)
        #expect(growth == .noRoom(widest: CGRect(x: 0, y: 50, width: 1512, height: 800)))
    }

    @Test func windowWiderThanTheScreenKeepsItsFrameWithoutRoom() {
        let frame = CGRect(x: -20, y: 50, width: 1550, height: 800)
        #expect(WindowGrowth(frame: frame, width: 1600, visible: screen) == .noRoom(widest: frame))
    }

    private func room(_ sidebar: SidebarMode) -> WindowRoom {
        WindowRoom(sidebar: sidebar, sidebarWidth: 270)
    }

    @Test func chromeFollowsTheSidebarMode() {
        #expect(room(.expanded).chrome == 270)
        #expect(room(.dock).chrome == 0)
        #expect(room(.hidden).chrome == 0)
    }

    @Test func screenLimitPreservesDividerWidths() {
        #expect(WindowRoom.columnScale(minimum: 1442, floor: 722, dividers: 2) == 0.5)
        #expect(WindowRoom.columnScale(minimum: 1442, floor: 1442, dividers: 2) == 1)
    }

    /// Crash of 2026-11-18: a 1000 pt window grew to 2004 pt because a second growth measured the grown window against
    /// the detail width of the layout before the growth.
    @Test func growthOnceGrownFits() {
        let grown = CGRect(x: 100, y: 50, width: 1062, height: 800)
        #expect(room(.dock).growth(frame: CGRect(x: 100, y: 50, width: 1000, height: 800), minimum: 1062, visible: screen) == .grow(to: grown))
        #expect(room(.dock).growth(frame: grown, minimum: 1062, visible: screen) == .fits)
    }

    /// Crash of 2026-11-18: three chat splits with the sidebar expanded need 1712 pt on a 1512 pt screen.
    @Test func growthStopsAtTheScreen() {
        let growth = room(.expanded).growth(frame: CGRect(x: 0, y: 50, width: 1502, height: 800), minimum: 1442, visible: screen)
        #expect(growth == .noRoom(widest: CGRect(x: 0, y: 50, width: 1512, height: 800)))
    }

    @Test func detailFloorLeavesTheSidebarItsRoomOnTheScreen() {
        #expect(WindowRoom.detailFloor(minimum: 900, visible: screen, sidebar: 270) == 900)
        #expect(WindowRoom.detailFloor(minimum: 1322, visible: screen, sidebar: 270) == 1242)
        #expect(WindowRoom.detailFloor(minimum: 1322, visible: CGRect(x: 0, y: 0, width: 200, height: 600), sidebar: 270) == 0)
    }
}
