import FlockKit
import Foundation
import Testing

@Suite struct ViewsTests {
    @Test func restoresWindowRelativeToRearrangedDisplay() throws {
        var window = FlockWindow()
        let screen = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        let frame = CGRect(x: -2400, y: 340, width: 1400, height: 1000)
        window.placement = FlockWindowPlacement(display: "external", frame: frame, visible: screen)
        let data = try JSONEncoder().encode(window)
        let saved = try #require(JSONDecoder().decode(FlockWindow.self, from: data).placement)
        #expect(saved.display == "external")
        #expect(saved.frame(on: [("external", screen)], fallback: screen) == frame)
        let moved = CGRect(x: 1920, y: -200, width: 2560, height: 1400)
        #expect(saved.frame(on: [("other", screen), ("external", moved)], fallback: screen) == CGRect(x: 2080, y: 100, width: 1400, height: 1000))
    }

    @Test func preservesSpanningWindowOnlyWhileBothScreensAreAvailable() {
        let left = CGRect(x: 0, y: 0, width: 1920, height: 1050)
        let right = left.offsetBy(dx: left.width, dy: 0)
        let frame = CGRect(x: 1070, y: 100, width: 1400, height: 820)
        let saved = FlockWindowPlacement(display: "left", frame: frame, visible: left)
        #expect(saved.frame(on: [("left", left), ("right", right)], fallback: right) == frame)
        #expect(saved.frame(on: [("left", left)], fallback: left) == frame.offsetBy(dx: -550, dy: 0))
    }

    @Test func fitsWindowOnSmallerFallbackScreen() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let frame = CGRect(x: 900, y: 200, width: 1600, height: 1200)
        let saved = FlockWindowPlacement(display: "external", frame: frame, visible: screen)
        let fallback = CGRect(x: -1800, y: 30, width: 1800, height: 1100)
        #expect(saved.frame(on: [("other", fallback)], fallback: fallback) == CGRect(x: -1600, y: 30, width: 1600, height: 1100))
    }

    @Test func invalidPlacementDoesNotDiscardWindow() throws {
        let window = FlockWindow()
        var record = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(window)) as? [String: Any])
        record["placement"] = ["left": 0, "top": 0, "size": [0, -1]] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: record)
        #expect(try JSONDecoder().decode(FlockWindow.self, from: data) == window)
    }

    @Test func restoresCollapsedWorkspacesAndAcceptsOlderWindows() throws {
        var window = FlockWindow()
        window.collapsedWorkspaces = ["one", "three"]
        let data = try JSONEncoder().encode(window)
        #expect(try JSONDecoder().decode(FlockWindow.self, from: data) == window)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "collapsedWorkspaces")
        let old = try JSONSerialization.data(withJSONObject: legacy)
        #expect(try JSONDecoder().decode(FlockWindow.self, from: old).collapsedWorkspaces.isEmpty)
    }

    @Test func restoresEmptyColumnsZoomAndFocusOrder() throws {
        var window = FlockWindow()
        let left = UUID(), empty = UUID(), right = UUID()
        window.updateColumns([(left, "first", nil, 3), (empty, nil, "workspace", 1), (right, "second", nil, 2)],
                             focus: right, zoomed: true, recency: [right, left, empty])
        var restored = try JSONDecoder().decode(FlockWindow.self, from: JSONEncoder().encode(window))
        #expect(restored == window)
        #expect(restored.selectedView.splits[1].sessionID == nil)
        #expect(restored.selectedView.splits[1].landingWorkspace == "workspace")
        restored.removeSessions(["second"])
        #expect(restored.selectedView.focusedSplitID == left)
        #expect(restored.selectedView.recency == [left, empty])
        restored.removeSessions(["first"])
        #expect(restored.selectedView.focusedSplitID == empty)
        #expect(restored.selectedView.zoomed == false)
    }

    @Test func switchingRestoresFocusAndWeightsAcrossWorkspaces() throws {
        var main = FlockWindow()
        #expect(main.selectedView.name == nil)
        main.show(sessionID: "first/claude")
        main.addSplit(sessionID: "second/codex")
        main.addSplit(sessionID: "first/shell")
        main.focusSplit(main.selectedView.splits[1].id)
        main.setWeights([2, 3, 1])
        let temporary = main.selectedView
        main.addView(name: "Review")
        main.show(sessionID: "second/codex")
        var side = FlockWindow()
        side.show(sessionID: "first/shell")

        let data = try JSONEncoder().encode([main, side])
        var restored = try JSONDecoder().decode([FlockWindow].self, from: data)
        #expect(restored == [main, side])
        restored[0].selectView(temporary.id)
        #expect(restored[0].selectedView == temporary)
        restored[0].show(sessionID: "second/shell")
        #expect(restored[0].selectedView.splits.map(\.sessionID) == ["first/claude", "second/shell", "first/shell"])
        restored[0].selectView(main.selectedViewID)
        #expect(restored[0].selectedView == main.selectedView)
        #expect(restored[1] == side)
    }

    @Test func closingReferencesKeepsOtherViewsAndLeavesAnEmptyDefault() {
        var window = FlockWindow()
        window.show(sessionID: "terminal")
        let first = window.selectedView
        window.addView()
        window.renameView(window.selectedViewID, name: "  Main ")
        #expect(window.selectedView.name == "Main")
        window.show(sessionID: "terminal")
        window.addSplit(sessionID: "review")
        let splits = window.selectedView.splits
        window.closeSplit(splits[1].id)
        #expect(window.selectedView.focusedSplitID == splits[0].id)
        window.closeSplit(splits[0].id)
        #expect(window.selectedView.focusedSplitID == nil)
        window.closeView(window.selectedViewID)
        #expect(window.selectedView == first)
        window.closeView(first.id)
        #expect(window.views.count == 1)
        #expect(window.selectedView.name == nil)
        #expect(window.selectedView.splits.isEmpty)
    }

    @Test func archivePrunesEveryViewAndPreservesFocus() throws {
        var window = FlockWindow()
        window.show(sessionID: "one")
        window.addSplit(sessionID: "retired")
        window.addView(name: "Side")
        window.addSplit(sessionID: "retired")
        window.removeSessions(["retired"])
        #expect(window.views[0].focusedSplitID == window.views[0].splits.first?.id)
        #expect(window.selectedView.splits.isEmpty)
        #expect(window.selectedView.focusedSplitID == nil)
        _ = try JSONDecoder().decode(FlockWindow.self, from: JSONEncoder().encode(window))
    }

    @Test func invalidWeightsAndStaleSelectionsAreIgnored() {
        var window = FlockWindow()
        window.show(sessionID: "terminal")
        let previous = window
        window.setWeights([0])
        window.setWeights([1, 2])
        window.setWeights([.nan])
        window.selectView(UUID())
        window.focusSplit(UUID())
        #expect(window == previous)
    }

    @Test func invalidSelectionCannotBeRestored() throws {
        let window = FlockWindow()
        let data = try JSONEncoder().encode(window)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["selectedViewID"] = UUID().uuidString
        let invalid = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(FlockWindow.self, from: invalid)
        }
    }
}
