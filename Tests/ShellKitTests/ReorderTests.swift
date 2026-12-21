import Foundation
import HerdrKit
import ShellKit
import Testing

/// Insert indices follow herdr 0.9.5: [w1 w2 w3 w4] with `workspace.move w4 → 0` gives [w4 w1 w2 w3], then
/// `w4 → 2` gives [w1 w4 w2 w3]; `tab.move` counts the same way; insert index count appends, count + 1 fails.
@Suite struct ReorderTests {
    let order = ["a", "b", "c", "d"]

    @Test func workspaceDropUsesNearestSectionBoundary() {
        // Expanded, collapsed, and expanded again.
        let boundaries: [CGFloat] = [0.0, 120, 150, 240]
        #expect(Reorder.workspaceSlot(at: -1, boundaries: boundaries) == 0)
        #expect(Reorder.workspaceSlot(at: 59, boundaries: boundaries) == 0)
        #expect(Reorder.workspaceSlot(at: 60, boundaries: boundaries) == 1)
        #expect(Reorder.workspaceSlot(at: 134, boundaries: boundaries) == 1)
        #expect(Reorder.workspaceSlot(at: 136, boundaries: boundaries) == 2)
        #expect(Reorder.workspaceSlot(at: 210, boundaries: boundaries) == 3)
        #expect(Reorder.workspaceSlot(at: 300, boundaries: boundaries) == 3)
    }

    @Test func onMoveDestinationIsTheInsertIndex() {
        #expect(Reorder.insertIndex(source: 3, destination: 0, count: 4) == 0)
        #expect(Reorder.insertIndex(source: 0, destination: 4, count: 4) == 4)
    }

    @Test func onMoveToOwnSlotSendsNothing() {
        #expect(Reorder.insertIndex(source: 1, destination: 1, count: 4) == nil)
        #expect(Reorder.insertIndex(source: 1, destination: 2, count: 4) == nil)
        #expect(Reorder.insertIndex(source: 4, destination: 0, count: 4) == nil)
        #expect(Reorder.insertIndex(source: 0, destination: 5, count: 4) == nil)
    }

    @Test func dropOntoTakesTheTargetPlace() {
        #expect(Reorder.insertIndex(moving: "d", onto: "b", in: order) == 1)
        #expect(Reorder.insertIndex(moving: "a", onto: "c", in: order) == 3)
        #expect(Reorder.insertIndex(moving: "a", onto: "d", in: order) == 4)
        #expect(Reorder.insertIndex(moving: "a", onto: "a", in: order) == nil)
        #expect(Reorder.insertIndex(moving: "x", onto: "a", in: order) == nil)
    }

    @Test func stepsStopAtTheEnds() {
        #expect(Reorder.insertIndex(moving: "b", by: -1, in: order) == 0)
        #expect(Reorder.insertIndex(moving: "b", by: 1, in: order) == 3)
        #expect(Reorder.insertIndex(moving: "a", by: -1, in: order) == nil)
        #expect(Reorder.insertIndex(moving: "d", by: 1, in: order) == nil)
    }

    @Test func paneSwapsWithThePaneItLandsOn() {
        #expect(Reorder.swapTarget(source: 0, destination: 2, in: order) == "b")
        #expect(Reorder.swapTarget(source: 3, destination: 0, in: order) == "a")
        #expect(Reorder.swapTarget(source: 0, destination: 4, in: order) == "d")
        #expect(Reorder.swapTarget(source: 1, destination: 1, in: order) == nil)
        #expect(Reorder.swapTarget(source: 1, destination: 2, in: order) == nil)
        #expect(Reorder.swapTarget(moving: "c", by: -1, in: order) == "b")
        #expect(Reorder.swapTarget(moving: "d", by: 1, in: order) == nil)
    }
}

@Suite struct SidebarSelectionTests {
    let p1 = PaneID(rawValue: "w1:p1"), p2 = PaneID(rawValue: "w1:p2"), p3 = PaneID(rawValue: "w1:p3")

    @Test func draftsOpenAloneAndStayOutOfBulkActions() {
        let workspace = WorkspaceID(rawValue: "w1")
        var selection = SidebarSelection()
        #expect(selection.selectItems([.pane(p1), .draft(workspace), .pane(p2)]) == nil)
        #expect(selection.items(focused: nil, draft: workspace) == [.pane(p1), .pane(p2)])
        #expect(selection.selectItems([.draft(workspace)]) == .draft(workspace))
        #expect(selection.panes.isEmpty)
        #expect(selection.items(focused: nil, draft: workspace) == [.draft(workspace)])
        #expect(selection.selectItems([.pane(p2)]) == .pane(p2))
    }

    @Test func singleSelectionShowsThePane() {
        var selection = SidebarSelection()
        #expect(selection.select([p2]) == p2)
        #expect(!selection.isMultiple)
        #expect(selection.shown(focused: p2) == [p2])
    }

    @Test func severalPanesFormTheirOwnSelection() {
        var selection = SidebarSelection()
        #expect(selection.select([p1, p3]) == nil)
        #expect(selection.shown(focused: p2) == [p1, p3])
        // ⌘-click back down to one pane shows that pane.
        #expect(selection.select([p3]) == p3)
        #expect(selection.shown(focused: p3) == [p3])
    }

    @Test func emptySelectionKeepsTheFocusedPane() {
        var selection = SidebarSelection()
        _ = selection.select([p1, p2])
        #expect(selection.select([]) == nil)
        #expect(selection.shown(focused: p1) == [p1])
    }

    @Test func menuTargetsTheSelectionWhenClickedInside() {
        var selection = SidebarSelection()
        _ = selection.select([p3, p1])
        #expect(selection.targets(clicked: p3, order: [p1, p2, p3]) == [p1, p3])
        #expect(selection.targets(clicked: p2, order: [p1, p2, p3]) == [p2])
    }
}
