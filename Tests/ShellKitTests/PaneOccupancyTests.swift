import HerdrKit
import ShellKit
import Testing

@Suite struct PaneOccupancyTests {
    private let p1 = PaneID(rawValue: "w1:p1")
    private let p2 = PaneID(rawValue: "w1:p2")
    private let p3 = PaneID(rawValue: "w1:p3")
    private let p4 = PaneID(rawValue: "w1:p4")

    @Test func classifiesFocusedOtherSplitOtherWindowAndClosed() {
        var layout = SplitLayout(columns: [(p1, .chat), (p2, .chat)])
        layout.reveal(p2, target: .splitShowingPane)
        let occupancy = PaneOccupancy(layout: layout, others: [SplitLayout(columns: [(p3, .chat), (p1, .chat)])])
        #expect(occupancy.presence(of: p2) == .focused)
        #expect(occupancy.presence(of: p1) == .split)
        #expect(occupancy.presence(of: p3) == .otherWindow)
        #expect(occupancy.presence(of: p4) == nil)
    }

    @Test func slotNamesPositionAmongSplits() {
        let layout = SplitLayout(columns: [(p1, .chat), (p2, .chat), (p3, .terminal)])
        let occupancy = PaneOccupancy(layout: layout)
        #expect(occupancy.slot(of: p1) == SplitSlot(position: 0, count: 3))
        #expect(occupancy.slot(of: p3) == SplitSlot(position: 2, count: 3))
        #expect(occupancy.slot(of: p4) == nil)
        #expect(PaneOccupancy(layout: SplitLayout(pane: p1)).slot(of: p1) == nil)
    }

    @Test func slotOfPaneInTwoSplitsIsControllingSplit() {
        var layout = SplitLayout(columns: [(p1, .chat), (p2, .chat)])
        layout.addSplit(showing: p1)
        #expect(PaneOccupancy(layout: layout).slot(of: p1) == SplitSlot(position: 1, count: 3))
        layout.focus(layout.splits[2].id)
        // Focus on another pane keeps the slot on the split of p1 focused last.
        #expect(PaneOccupancy(layout: layout).slot(of: p1) == SplitSlot(position: 1, count: 3))
        layout.focus(layout.splits[0].id)
        #expect(PaneOccupancy(layout: layout).slot(of: p1) == SplitSlot(position: 0, count: 3))
    }

    @Test func zoomedSplitsStayOpen() {
        var layout = SplitLayout(columns: [(p1, .chat), (p2, .chat)])
        layout.toggleZoom()
        #expect(PaneOccupancy(layout: layout).presence(of: p2) == .split)
    }
}
