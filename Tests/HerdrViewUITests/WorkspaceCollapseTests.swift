import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing
import TestSupport

@MainActor struct WorkspaceCollapseTests {
    @Test func currentWorkspaceTogglesAlone() throws {
        let model = WindowModel.restoredForTests()
        model.restoreLayout(SplitLayout(columns: [(pane: PaneID(rawValue: "w1:p1"), mode: .chat)]))
        let workspace = try #require(model.focusedWorkspace)
        model.perform(.toggleWorkspaceCollapse)
        #expect(model.collapsedWorkspaces == [workspace])
        model.perform(.toggleWorkspaceCollapse)
        #expect(model.collapsedWorkspaces.isEmpty)
    }

    @Test func allWorkspacesCollapseUntilNoneIsExpanded() throws {
        let model = WindowModel.restoredForTests()
        let store = try #require(model.services.session as? FakeHerdrSessionStore)
        let first = try #require(store.snapshot.workspaces.first)
        var second = first
        second.id = WorkspaceID(rawValue: "w2")
        store.snapshot.workspaces.append(second)
        let all: Set = [first.id, second.id]
        model.collapsedWorkspaces = [first.id]
        model.perform(.toggleAllWorkspacesCollapse)
        #expect(model.collapsedWorkspaces == all)
        model.perform(.toggleAllWorkspacesCollapse)
        #expect(model.collapsedWorkspaces.isEmpty)
    }
}
