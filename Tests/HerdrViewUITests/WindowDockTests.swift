import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing

/// Which layout changes open the dock of a split: a pane change in an existing split does; restoration, a link layout,
/// the automatic first pane and a new split do not.
@MainActor struct WindowDockTests {
    private let p1 = PaneID(rawValue: "w1:p1")
    private let p2 = PaneID(rawValue: "w1:p2")

    private func window() -> WindowModel { WindowModel.restoredForTests() }

    private func anyDockShown(_ model: WindowModel) -> Bool {
        model.layout.splits.contains { model.reveals.isShown($0.id) }
    }

    @Test func automaticFirstPaneOpensNoDock() {
        let model = window()
        #expect(model.focusedPane != nil)
        #expect(!anyDockShown(model))
    }

    @Test func lateRestorationOpensNoDock() {
        let model = window()
        model.restoreLayout(SplitLayout(columns: [(pane: p1, mode: .chat), (pane: p2, mode: .chat)]))
        #expect(model.layout.splits.count == 2)
        #expect(!anyDockShown(model))
    }

    @Test func restorationKeepingTheSplitOpensNoDock() {
        let model = window()
        var restored = model.layout
        restored.reveal(restored.focusedSplit.pane == p1 ? p2 : p1)
        model.restoreLayout(restored)
        #expect(model.layout == restored)
        #expect(!anyDockShown(model))
    }

    @Test func linkLayoutOpensNoDock() {
        let model = window()
        model.adopt(SplitLayout(columns: [(pane: p1, mode: .terminal)]))
        #expect(!anyDockShown(model))
    }

    @Test func paneChangeInSplitOpensItsDock() {
        let model = window()
        let other = model.focusedPane == p1 ? p2 : p1
        model.show(other, target: .focusedSplit)
        #expect(model.reveals.isShown(model.layout.focused))
    }

    @Test func newSplitShowingPaneOpensNoDock() {
        let model = window()
        model.openInNewSplit(model.focusedPane == p1 ? p2 : p1)
        #expect(model.layout.splits.count == 2)
        #expect(!anyDockShown(model))
    }

    @Test func closedPaneReplacedInSplitOpensItsDock() {
        let model = window()
        let shown = model.layout.focusedSplit
        let other = shown.pane == p1 ? p2 : p1
        let workspace = WorkspaceID(rawValue: "w1")
        model.layout.replaceClosedPanes(
            previousOrder: [PanePlace(pane: p1, workspace: workspace), PanePlace(pane: p2, workspace: workspace)],
            order: [PanePlace(pane: other, workspace: workspace)]
        )
        #expect(model.layout.focusedSplit.pane == other)
        #expect(model.reveals.isShown(shown.id))
    }
}

@MainActor @Test func switchingDraftsClearsSidebarMultiSelection() {
    let model = WindowModel.restoredForTests()
    model.layout.showDraft(WorkspaceID(rawValue: "w1"))
    _ = model.sidebarSelection.select([PaneID(rawValue: "w1:p1"), PaneID(rawValue: "w1:p2")])
    model.layout.showDraft(WorkspaceID(rawValue: "w2"))
    #expect(!model.sidebarSelection.isMultiple)
}
