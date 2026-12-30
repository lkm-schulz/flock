import Foundation
import HerdrKit
import KeymapKit
@testable import ShellKit
import Testing

/// Two workspaces; w1 has tabs t1 (claude p1, shell p2) and t2 (claude p3); w2 has t3 (codex p4).
/// Integrations for Claude Code only, so the codex pane has no chat.
private let claudeOnly = AgentSupport(chatKinds: ["claude"])

private let snapshot: SessionSnapshot = {
    func pane(_ id: String, _ tab: String, agent: String? = nil) -> Pane {
        let workspace = String(id.prefix(2))
        return Pane(
            id: PaneID(rawValue: id), terminalID: TerminalID(rawValue: "term_\(id)"),
            workspaceID: WorkspaceID(rawValue: workspace), tabID: TabID(rawValue: "\(workspace):\(tab)"),
            label: nil, cwd: "/src/\(id)", agent: agent
        )
    }
    func agent(_ pane: Pane, kind: String, status: AgentStatus) -> Agent {
        Agent(
            id: pane.id, terminalID: pane.terminalID, workspaceID: pane.workspaceID, tabID: pane.tabID, agent: kind,
            name: "agent-\(pane.id.rawValue)", status: status
        )
    }
    let panes = [
        pane("w1:p1", "t1", agent: "claude"), pane("w1:p2", "t1"), pane("w1:p3", "t2", agent: "claude"),
        pane("w2:p4", "t3", agent: "codex"),
    ]
    return SessionSnapshot(
        workspaces: [
            Workspace(id: "w2", number: 2, label: "infra", activeTabID: "w2:t3"),
            Workspace(id: "w1", number: 1, label: "app", activeTabID: "w1:t2"),
        ],
        // Herdr lists tabs in display order; `number` is the creation order.
        tabs: [
            Tab(id: "w1:t1", workspaceID: "w1", number: 1, label: "main"),
            Tab(id: "w1:t2", workspaceID: "w1", number: 2, label: "docs"),
            Tab(id: "w2:t3", workspaceID: "w2", number: 1, label: "ops"),
        ],
        panes: panes,
        agents: [
            agent(panes[0], kind: "claude", status: .working), agent(panes[2], kind: "claude", status: .blocked),
            agent(panes[3], kind: "codex", status: .idle),
        ]
    )
}()

@Suite struct SplitLayoutTests {
    @Test func addCloseAndCycle() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p3")
        layout.addSplit(showing: nil)
        #expect(layout.splits.map(\.pane) == ["w1:p1", "w1:p3", nil])
        #expect(layout.focusedIndex == 2)

        layout.cycleFocus(by: 1)
        #expect(layout.focusedSplit.pane == "w1:p1")
        layout.cycleFocus(by: -1)
        #expect(layout.focusedIndex == 2)

        let closedThird = layout.closeFocused()
        #expect(closedThird)
        #expect(layout.focusedSplit.pane == "w1:p3")
        let closedSecond = layout.closeFocused()
        let closedLast = layout.closeFocused()
        #expect(closedSecond && !closedLast)
        #expect(layout.splits.map(\.pane) == ["w1:p1"])
    }

    @Test func revealTargetDecidesForPaneShownElsewhere() {
        var switching = SplitLayout(pane: "w1:p1")
        switching.addSplit(showing: "w1:p3")
        switching.reveal("w1:p1", target: .splitShowingPane)
        #expect(switching.focusedIndex == 0)
        #expect(switching.splits.map(\.pane) == ["w1:p1", "w1:p3"])
        switching.reveal("w2:p4", target: .splitShowingPane)
        #expect(switching.splits.map(\.pane) == ["w2:p4", "w1:p3"])

        var showing = SplitLayout(pane: "w1:p1")
        showing.addSplit(showing: "w1:p3")
        showing.reveal("w1:p1", target: .focusedSplit)
        #expect(showing.focusedIndex == 1)
        #expect(showing.splits.map(\.pane) == ["w1:p1", "w1:p1"])
        // The focused split shows the pane now, so it controls the pane; the first split mirrors it.
        #expect(showing.controllingSplit(of: "w1:p1")?.id == showing.splits[1].id)
        #expect(!showing.controls(showing.splits[0].id))
    }

    @Test func addSplitDuplicatesAndTakesControl() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p1")
        #expect(layout.splits.map(\.pane) == ["w1:p1", "w1:p1"])
        #expect(layout.focusedIndex == 1)
        #expect(layout.controllingSplit(of: "w1:p1")?.id == layout.splits[1].id)
        #expect(layout.controls(layout.splits[1].id))
        #expect(!layout.controls(layout.splits[0].id))
    }

    @Test func controlFollowsFocusAndStaysWithLastFocusedSplit() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p1")
        layout.addSplit(showing: "w1:p3")
        let first = layout.splits[0].id, second = layout.splits[1].id
        // Focus on an unrelated split leaves control with the split of p1 focused last.
        #expect(layout.controllingSplit(of: "w1:p1")?.id == second)
        layout.focus(first)
        #expect(layout.controllingSplit(of: "w1:p1")?.id == first)
        #expect(layout.controls(first) && !layout.controls(second))
        layout.cycleFocus(by: -1)
        #expect(layout.controllingSplit(of: "w1:p1")?.id == first)
        // Closing the controlling split hands control to the remaining one.
        layout.focus(first)
        _ = layout.closeFocused()
        #expect(layout.controllingSplit(of: "w1:p1")?.id == second)
        #expect(layout.controllingSplit(of: "w9:p9") == nil)
        #expect(layout.controls(layout.splits[1].id))
    }

    @Test func revealOfSwitchingTargetFocusesControllingSplit() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p1")
        layout.addSplit(showing: "w1:p3")
        layout.focus(layout.splits[0].id)
        layout.focus(layout.splits[2].id)
        layout.reveal("w1:p1", target: .splitShowingPane)
        #expect(layout.focusedIndex == 0)
    }

    @Test func zoomShowsOnlyFocusedAndNeedsTwoSplits() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.toggleZoom()
        #expect(!layout.zoomed)
        layout.addSplit(showing: "w1:p3")
        layout.toggleZoom()
        #expect(layout.visibleSplits.map(\.pane) == ["w1:p3"])
        layout.cycleFocus(by: 1)
        #expect(layout.visibleSplits.map(\.pane) == ["w1:p1"])
        layout.addSplit(showing: nil)
        #expect(!layout.zoomed)
    }

    @Test func dividerDragSharesWeightOfItsTwoColumns() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p2")
        layout.addSplit(showing: "w1:p3")
        // The third column sits at its minimum width (400 points where its weight asks for 300); its weight stays,
        // and the dragged pair splits its own weight of 2 in proportion to the new widths.
        layout.dragDivider(0, leftWidth: 300, rightWidth: 200)
        #expect(zip(layout.splits.map(\.weight), [1.2, 0.8, 1]).allSatisfy { abs($0 - $1) < 1e-9 })
        layout.dragDivider(1, leftWidth: 100, rightWidth: 300)
        #expect(zip(layout.splits.map(\.weight), [1.2, 0.45, 1.35]).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test func dividerDragIgnoresInvalidInput() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p2")
        let before = layout
        layout.dragDivider(1, leftWidth: 100, rightWidth: 100)
        layout.dragDivider(-1, leftWidth: 100, rightWidth: 100)
        layout.dragDivider(0, leftWidth: 0, rightWidth: 100)
        #expect(layout == before)
        layout.toggleZoom()
        layout.dragDivider(0, leftWidth: 300, rightWidth: 100)
        #expect(layout.splits.map(\.weight) == before.splits.map(\.weight))
    }

    @Test func arrangementIgnoresDividerMoves() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p3")
        let before = layout.arrangement
        layout.dragDivider(0, leftWidth: 600, rightWidth: 200)
        #expect(layout.arrangement == before)
        #expect(layout != before)
        layout.cycleFocus(by: 1)
        #expect(layout.arrangement != before)
        #expect(layout.arrangement.focusedSplit.pane == "w1:p1")
    }

    @Test func closingPaneSkipsCollapsedReplacementsAndKeepsOpenSplits() {
        let places = [
            PanePlace(pane: "closing", workspace: "w1"), PanePlace(pane: "hidden", workspace: "w1"),
            PanePlace(pane: "open", workspace: "w1"), PanePlace(pane: "visible", workspace: "w2"),
        ]
        var layout = SplitLayout(pane: "closing")
        layout.addSplit(showing: "open")
        layout.replaceClosedPanes(previousOrder: places, order: Array(places.dropFirst()), collapsedWorkspaces: ["w1"])
        #expect(layout.splits.map(\.pane) == ["visible", "open"])
    }

    @Test func emptyWorkspaceKeepsItsSplitUntilTheFirstSessionOpens() {
        var layout = SplitLayout(pane: "other")
        layout.addSplit(showing: "last")
        let other = PanePlace(pane: "other", workspace: "w1")
        let last = PanePlace(pane: "last", workspace: "w2")
        layout.replaceClosedPanes(previousOrder: [last, other], order: [other], openWorkspaces: ["w1", "w2"])
        #expect(layout.focusedSplit.landingWorkspace == "w2")
        #expect(layout.focusedSplit.pane == nil)
        layout.cycleFocus(by: -1)
        layout.replaceClosedPanes(previousOrder: [other], order: [other, last], openWorkspaces: ["w1", "w2"])
        #expect(layout.focusedSplit.pane == "other")
        layout.cycleFocus(by: 1)
        #expect(layout.focusedSplit.pane == "last")
        #expect(layout.focusedSplit.landingWorkspace == nil)
        layout.showLanding("w3")
        layout.replaceClosedPanes(previousOrder: [other, last], order: [other, last], openWorkspaces: ["w1", "w2"])
        #expect(layout.focusedSplit.landingWorkspace == nil)
        layout.showLanding("w3")
        layout.reveal("last")
        #expect(layout.focusedSplit.landingWorkspace == nil)
        #expect(layout.splits.first?.pane == "other")
    }

    @Test func closedPaneHandsSplitToNextPaneInOrder() {
        let w1 = WorkspaceID(rawValue: "w1"), w2 = WorkspaceID(rawValue: "w2")
        func places(_ ids: [String]) -> [PanePlace] {
            ids.map { PanePlace(pane: PaneID(rawValue: $0), workspace: $0.hasPrefix("w1") ? w1 : w2) }
        }
        var layout = SplitLayout(pane: "w1:p2")
        layout.addSplit(showing: "w1:p3")
        // p2 closes: p3 is the next pane but another split shows it, so p4 follows.
        layout.replaceClosedPanes(previousOrder: places(["w1:p1", "w1:p2", "w1:p3", "w1:p4", "w2:p1"]),
                                  order: places(["w1:p1", "w1:p3", "w1:p4", "w2:p1"]))
        #expect(layout.splits.map(\.pane) == ["w1:p4", "w1:p3"])
        // The last pane of a workspace closes: the pane before it in the workspace wins over the next workspace.
        layout.replaceClosedPanes(previousOrder: places(["w1:p1", "w1:p3", "w1:p4", "w2:p1"]),
                                  order: places(["w1:p1", "w1:p3", "w2:p1"]))
        #expect(layout.splits.map(\.pane) == ["w1:p1", "w1:p3"])
        // A workspace without other panes hands over to the next workspace.
        var single = SplitLayout(pane: "w1:p1")
        single.replaceClosedPanes(previousOrder: places(["w1:p1", "w2:p1"]), order: places(["w2:p1"]))
        #expect(single.splits.map(\.pane) == ["w2:p1"])
        // Nothing left to show.
        single.replaceClosedPanes(previousOrder: places(["w2:p1"]), order: [])
        #expect(single.splits.map(\.pane) == [nil])
    }

    @Test func terminalShowsForTerminalModeOrPaneWithoutChat() {
        #expect(Split(pane: "w1:p1", mode: .terminal).showsTerminal(in: snapshot, agents: claudeOnly))
        #expect(!Split(pane: "w1:p1", mode: .chat).showsTerminal(in: snapshot, agents: claudeOnly))
        #expect(Split(pane: "w1:p2", mode: .chat).showsTerminal(in: snapshot, agents: claudeOnly))
        #expect(Split(pane: "w2:p4", mode: .chat).showsTerminal(in: snapshot, agents: claudeOnly))
        #expect(!Split(pane: nil, mode: .terminal).showsTerminal(in: snapshot, agents: claudeOnly))
        #expect(!Split(pane: "w9:p9", mode: .terminal).showsTerminal(in: snapshot, agents: claudeOnly))
        // A registered codex integration gives its pane a chat.
        #expect(!Split(pane: "w2:p4", mode: .chat).showsTerminal(in: snapshot, agents: AgentSupport(chatKinds: ["claude", "codex"])))
        #expect(Split(pane: "w1:p1", mode: .chat).showsTerminal(in: snapshot, agents: .none))
    }

    @Test func paneChangeListsOnlyExistingVisibleSplits() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p2")
        let first = layout.splits[0].id, second = layout.splits[1].id
        var changed = layout
        // A new split showing a pane is no pane change.
        changed.addSplit(showing: "w1:p3")
        #expect(changed.splitsShowingOtherPane(than: layout).isEmpty)
        changed.focus(first)
        changed.reveal("w1:p4")
        #expect(changed.splitsShowingOtherPane(than: layout) == [first])
        // A split left without a pane is no pane change.
        var emptied = layout
        emptied.replaceClosedPanes(previousOrder: [PanePlace(pane: "w1:p2", workspace: "w1")], order: [])
        #expect(emptied.splitsShowingOtherPane(than: layout).isEmpty)
        // While zoomed, only the zoomed split counts.
        var zoomed = layout
        zoomed.toggleZoom()
        let places = ["w1:p1", "w1:p2", "w1:p3", "w1:p4"].map { PanePlace(pane: PaneID(rawValue: $0), workspace: "w1") }
        zoomed.replaceClosedPanes(previousOrder: places, order: Array(places.suffix(2)))
        #expect(zoomed.splits.map(\.pane) == ["w1:p3", "w1:p4"])
        #expect(zoomed.splitsShowingOtherPane(than: layout) == [second])
        // A replaced layout shares no split.
        #expect(SplitLayout(pane: "w1:p3").splitsShowingOtherPane(than: layout).isEmpty)
    }

    @Test func roundTripsAndRepairsDecodedState() throws {
        var layout = SplitLayout(pane: "w1:p1")
        layout.addSplit(showing: "w1:p3", mode: .terminal)
        layout.toggleZoom()
        let data = try JSONEncoder().encode(layout)
        #expect(try JSONDecoder().decode(SplitLayout.self, from: data) == layout)

        // Control survives the round trip: the first split controls p1 after focus moved on to p3.
        var mirrored = SplitLayout(pane: "w1:p1")
        mirrored.addSplit(showing: "w1:p1")
        mirrored.addSplit(showing: "w1:p3")
        mirrored.focus(mirrored.splits[0].id)
        mirrored.focus(mirrored.splits[2].id)
        let decoded = try JSONDecoder().decode(SplitLayout.self, from: JSONEncoder().encode(mirrored))
        #expect(decoded.controllingSplit(of: "w1:p1")?.id == mirrored.splits[0].id)

        // Data without recency, written before splits could share a pane: the focused split leads, then column order.
        let first = UUID(), second = UUID()
        let old = Data("""
            {"splits":[{"id":"\(first)","pane":"w1:p1","mode":"chat","weight":1},
            {"id":"\(second)","pane":"w1:p1","mode":"chat","weight":1}],"focused":"\(second)","zoomed":false}
            """.utf8)
        let legacy = try JSONDecoder().decode(SplitLayout.self, from: old)
        #expect(legacy.controllingSplit(of: "w1:p1")?.id == second)

        let broken = Data(#"{"splits":[],"focused":"00000000-0000-0000-0000-000000000000"}"#.utf8)
        let repaired = try JSONDecoder().decode(SplitLayout.self, from: broken)
        #expect(repaired.splits.count == 1)
        #expect(repaired.focused == repaired.splits[0].id)
    }
}

@Suite struct SessionDropTests {
    @Test func headersAppendAndRowsChooseTheInsertionPoint() {
        func drop(_ workspace: WorkspaceID, _ row: PaneID?) -> SessionDrop? {
            SessionDrop(pane: "w1:p1", from: "w1", to: workspace, onto: row, in: snapshot)
        }
        #expect(drop("w1", nil) == .reorder("w1:t1", insertIndex: 2))
        #expect(drop("w1", "w1:p3") == .reorder("w1:t1", insertIndex: 2))
        #expect(drop("w2", nil) == .move("w2", before: nil))
        #expect(drop("w2", "w2:p4") == .move("w2", before: "w2:p4"))
        #expect(drop("w2", "w1:p3") == nil)
        #expect(drop("missing", nil) == nil)
        #expect(SessionDrop(pane: "w2:p4", from: "w1", to: "w2", onto: nil, in: snapshot) == nil)
    }
}

@Suite struct SessionNavigatorTests {
    let navigator = SessionNavigator(snapshot, agents: claudeOnly)

    @Test func ordersLikeTheSidebar() {
        #expect(navigator.orderedPanes.map(\.id) == ["w1:p1", "w1:p2", "w1:p3", "w2:p4"])
        #expect(navigator.orderedAgentPanes.map(\.id) == ["w1:p1", "w1:p3", "w2:p4"])
    }

    @Test func terminalCyclingDoesNotChangeAgentNumbers() {
        #expect(navigator.agentPane(offset: 1, from: "w1:p1") == "w1:p3")
        #expect(navigator.cycle(.sessions, offset: 1, from: "w1:p1") == "w1:p2")
        #expect(navigator.cycle(.sessions, offset: -1, from: "w1:p3") == "w1:p2")
        #expect(navigator.agentPane(at: 2) == "w1:p3")
    }

    @Test func sessionCyclesRespectFilterAndWorkspace() {
        #expect(navigator.cycle(.agents, offset: 1, from: "w1:p2") == "w1:p3")
        #expect(navigator.cycle(.agents, offset: -1, from: "w1:p2") == "w1:p1")
        #expect(navigator.cycle(.agents, offset: 1, from: "w1:p3") == "w2:p4")
        #expect(navigator.cycle(.sessions, offset: -1, from: "w1:p1") == "w2:p4")
        #expect(navigator.cycle(.workspaceSessions, offset: 1, from: "w1:p1") == "w1:p2")
        #expect(navigator.cycle(.workspaceSessions, offset: -1, from: "w1:p1") == "w1:p3")
        #expect(navigator.cycle(.workspaceAgents, offset: 1, from: "w1:p3") == "w1:p1")
        #expect(navigator.cycle(.workspaceAgents, offset: -1, from: "w1:p3") == "w1:p1")
        #expect(navigator.cycle(.workspaceAgents, offset: 1, from: nil, launcher: "w2") == "w2:p4")
        let nav = SessionNavigator(snapshot, agents: claudeOnly, collapsedWorkspaces: ["w1"])
        #expect(nav.cycle(.workspaceSessions, offset: 1, from: "w1:p1") == nil)
        #expect(nav.cycle(.agents, offset: 1, from: "w1:p1") == "w2:p4")
    }

    @Test func numberedNavigationUsesVisibleSidebarOrderAndRestartsInWorkspace() {
        #expect(navigator.numberedPanes(.sessions, workspace: "w2") == ["w1:p1", "w1:p2", "w1:p3", "w2:p4"])
        #expect(navigator.numberedPanes(.agents, workspace: nil) == ["w1:p1", "w1:p3", "w2:p4"])
        #expect(navigator.numberedPanes(.workspaceSessions, workspace: "w1") == ["w1:p1", "w1:p2", "w1:p3"])
        #expect(navigator.numberedPanes(.workspaceAgents, workspace: "w1") == ["w1:p1", "w1:p3"])
        #expect(navigator.numberedPanes(.workspaceAgents, workspace: "w2") == ["w2:p4"])
        #expect(navigator.numberedPanes(.workspaceSessions, workspace: nil).isEmpty)
        let nav = SessionNavigator(snapshot, agents: claudeOnly, collapsedWorkspaces: ["w1"])
        #expect(nav.numberedPanes(.sessions, workspace: nil) == ["w2:p4"])
        #expect(nav.numberedPanes(.workspaceAgents, workspace: "w1").isEmpty)
    }

    @Test func navigatesWithWrapAround() {
        #expect(navigator.workspace(offset: 1, from: "w2:p4") == "w1")
        #expect(navigator.workspace(offset: -1, from: nil) == "w2")
        #expect(navigator.tab(offset: 1, from: "w1:p3") == "w1:t1")
        #expect(navigator.tab(offset: -1, from: "w1:p1") == "w1:t2")
        #expect(navigator.agentPane(offset: 1, from: "w2:p4") == "w1:p1")
        #expect(navigator.agentPane(offset: 1, from: "w1:p2") == "w1:p1")
        #expect(navigator.representativePane(of: WorkspaceID("w1")) == "w1:p3")
    }

    @Test func agentShortcutsStartAtDraftAfterWorkspaceSessions() {
        var layout = SplitLayout(pane: "w1:p1")
        layout.showDraft("w1")
        let split = layout.focusedSplit
        #expect(navigator.agentPane(offset: 1, from: split.pane, launcher: split.launcherWorkspace) == "w2:p4")
        #expect(navigator.agentPane(offset: -1, from: split.pane, launcher: split.launcherWorkspace) == "w1:p3")
        #expect(navigator.agentPane(offset: 1, from: nil, launcher: "w2") == "w1:p1")
        let collapsed = SessionNavigator(snapshot, agents: claudeOnly, collapsedWorkspaces: ["w2"])
        #expect(collapsed.agentPane(offset: 1, from: nil, launcher: "w1") == "w1:p1")
        #expect(collapsed.agentPane(offset: -1, from: nil, launcher: "w1") == "w1:p3")
    }

    @Test func skipsCollapsedWorkspacesForIndexesAndWaitingAgents() {
        let nav = SessionNavigator(snapshot, agents: claudeOnly, collapsedWorkspaces: ["w1"])
        #expect(nav.workspace(at: 1) == "w2")
        #expect(nav.workspace(at: 2) == nil)
        #expect(nav.agentPane(at: 1) == "w2:p4")
        #expect(nav.agentPane(at: 2) == nil)
        #expect(nav.agentPane(offset: 1, from: "w2:p4", matching: { $0.id == "w1:p3" }) == nil)
        #expect(nav.tab(at: 1, from: "w1:p1") == "w2:t3")
        #expect(nav.tab(at: 2, from: "w1:p1") == nil)
    }

    @Test func cyclesFromCollapsedWorkspaceInSidebarOrder() {
        var session = snapshot
        session.workspaces.append(Workspace(id: "w3", number: 3, label: "build", activeTabID: "w3:t4"))
        session.tabs.append(Tab(id: "w3:t4", workspaceID: "w3", number: 1, label: "build"))
        session.panes.append(Pane(id: "w3:p5", terminalID: "term5", workspaceID: "w3", tabID: "w3:t4", agent: "claude"))
        session.agents.append(Agent(id: "w3:p5", terminalID: "term5", workspaceID: "w3", tabID: "w3:t4",
                                    agent: "claude", name: "build", status: .blocked))
        let nav = SessionNavigator(session, agents: claudeOnly, collapsedWorkspaces: ["w2"])
        #expect(nav.workspace(offset: 1, from: "w2:p4") == "w3")
        #expect(nav.workspace(offset: -1, from: "w2:p4") == "w1")
        #expect(nav.agentPane(offset: 1, from: "w2:p4") == "w3:p5")
        #expect(nav.agentPane(offset: -1, from: "w2:p4") == "w1:p3")
        #expect(nav.agentPane(offset: 1, from: "w1:p3") == "w3:p5")
        #expect(nav.tab(offset: 1, from: "w2:p4") == "w3:t4")
        #expect(nav.tab(offset: -1, from: "w2:p4") == "w1:t2")
    }

    @Test func skipsEmptyDropTargetsAfterCollapsedWorkspace() {
        var session = snapshot
        session.workspaces.append(Workspace(id: "empty", number: 3, label: "empty", activeTabID: ""))
        let nav = SessionNavigator(session, agents: claudeOnly, collapsedWorkspaces: ["w2"])
        #expect(nav.workspace(offset: 1, from: "w2:p4") == "w1")
        #expect(nav.tab(offset: 1, from: "w2:p4") == "w1:t1")
        #expect(nav.workspace(at: 2) == nil)
    }

    @Test func noNavigationWhenAllWorkspacesCollapsed() {
        let nav = SessionNavigator(snapshot, agents: claudeOnly, collapsedWorkspaces: ["w1", "w2"])
        #expect(nav.workspace(offset: 1, from: "w1:p1") == nil)
        #expect(nav.agentPane(offset: -1, from: "w2:p4") == nil)
        #expect(nav.tab(offset: 1, from: "w1:p1") == nil)
        #expect(nav.tab(at: 1, from: nil) == nil)
    }

    @Test func representativePaneOrder() {
        var withFocus = snapshot
        let area = LayoutRect(x: 0, y: 0, width: 10, height: 10)
        withFocus.layouts = [TabLayout(
            workspaceID: "w1", tabID: "w1:t1", area: area, focusedPaneID: "w1:p2",
            panes: [.init(paneID: "w1:p2", focused: true, rect: area)]
        )]
        let nav = SessionNavigator(withFocus, agents: claudeOnly)
        // Nothing viewed: Herdr focus in the tab, else first pane; active tab of the workspace.
        #expect(nav.representativePane(of: TabID("w1:t1")) == "w1:p2")
        #expect(nav.representativePane(of: TabID("w2:t3")) == "w2:p4")
        #expect(nav.representativePane(of: WorkspaceID("w1")) == "w1:p3")
        // Viewed panes win over Herdr focus; most recent first.
        #expect(nav.representativePane(of: TabID("w1:t1"), recent: ["w1:p3", "w1:p1", "w1:p2"]) == "w1:p1")
        // The workspace shows the tab last viewed, not the active one.
        #expect(nav.representativePane(of: WorkspaceID("w1"), recent: ["w2:p4", "w1:p1", "w1:p3"]) == "w1:p1")
        // Closed panes and panes in another tab or workspace are skipped.
        #expect(nav.representativePane(of: TabID("w1:t1"), recent: ["w9:p9", "w1:p3", "w2:p4"]) == "w1:p2")
        #expect(nav.representativePane(of: WorkspaceID("w2"), recent: ["w9:p9", "w1:p1"]) == "w2:p4")
    }

    @Test func indexesAreOneBased() {
        #expect(navigator.workspace(at: 1) == "w1")
        #expect(navigator.workspace(at: 3) == nil)
        #expect(navigator.tab(at: 2, from: "w1:p1") == "w1:t2")
        #expect(navigator.agentPane(at: 3) == "w2:p4")
    }

    @Test func nextPanePrefersUnshownChatPanes() {
        #expect(navigator.nextPane(after: "w1:p1", excluding: ["w1:p1"]) == "w1:p3")
        #expect(navigator.nextPane(after: "w1:p3", excluding: ["w1:p1", "w1:p3"]) == "w2:p4")
        #expect(navigator.nextPane(after: nil, excluding: Set(navigator.orderedPanes.map(\.id))) == nil)
        // With a codex chat, the codex pane wins over the shell pane before it.
        let both = SessionNavigator(snapshot, agents: AgentSupport(chatKinds: ["claude", "codex"]))
        #expect(both.nextPane(after: "w1:p1", excluding: ["w1:p1", "w1:p3"]) == "w2:p4")
        #expect(!navigator.hasChat("w2:p4"))
        #expect(both.hasChat("w2:p4"))
    }

    @Test func titleReadsTerminalTitlesThroughTheAgentRule() {
        var pane = snapshot.panes[3]
        pane.terminalTitleStripped = "Working | herdr | 019a0000-0000-7000-8000-000000000000"
        let strip = AgentSupport(chatKinds: ["codex"]) { title, kind in
            kind == "codex" ? title.replacingOccurrences(of: " | 019a0000-0000-7000-8000-000000000000", with: "") : title
        }
        #expect(SessionNavigator.title(of: pane, agent: nil, agents: strip) == "Working | herdr")
        #expect(SessionNavigator.title(of: pane, agent: nil, agents: .none) == pane.terminalTitleStripped)
        // A title that is only the thread id falls back to the next candidate.
        pane.cwd = "/src/herdr"
        let only = AgentSupport(chatKinds: ["codex"]) { _, _ in "" }
        #expect(SessionNavigator.title(of: pane, agent: nil, agents: only) == "herdr")
    }

    @Test func searchMatchesPaneTabAndWorkspaceFields() {
        let pane = snapshot.panes[3]
        #expect(navigator.matches(pane, query: "INFRA"))
        #expect(navigator.matches(pane, query: "ops"))
        #expect(navigator.matches(pane, query: "agent-w2"))
        #expect(navigator.matches(pane, query: " "))
        #expect(!navigator.matches(pane, query: "docs"))
    }

    @Test func activityHighlightsWaitingOnUser() {
        let panes = snapshot.panes
        #expect(PaneActivity(pane: panes[0], agent: snapshot.agents[0], hasPendingRequest: true) == .waitingOnUser)
        #expect(PaneActivity(pane: panes[0], agent: snapshot.agents[0], hasPendingRequest: false) == .working)
        #expect(PaneActivity(pane: panes[2], agent: snapshot.agents[1], hasPendingRequest: false) == .waitingOnUser)
        #expect(PaneActivity(pane: panes[1], agent: nil, hasPendingRequest: false) == .shell)
    }

    @Test func activityKeepsDoneAndIdleApart() {
        let pane = snapshot.panes[0]
        var agent = snapshot.agents[0]
        agent.status = .done
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false) == .done)
        agent.status = .idle
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false) == .idle)
    }

    /// Codex after the root turn: Herdr idle while subagents work, blocked during an async question.
    @Test func reportedActivityReplacesHerdrStatus() {
        let pane = snapshot.panes[0]
        var agent = snapshot.agents[0]
        agent.status = .idle
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false, reported: .working) == .working)
        agent.status = .blocked
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false, reported: .working) == .working)
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false, reported: .idle) == .idle)
        agent.status = .working
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: false, reported: .waitingOnUser) == .waitingOnUser)
        #expect(PaneActivity(pane: pane, agent: agent, hasPendingRequest: true, reported: .idle) == .waitingOnUser)
    }

    @Test func reportedIdleKeepsUnseenDone() {
        var agent = snapshot.agents[0]
        agent.status = .done
        #expect(PaneActivity(pane: snapshot.panes[0], agent: agent, hasPendingRequest: false, reported: .idle) == .done)
        #expect(PaneActivity(pane: snapshot.panes[0], agent: agent, hasPendingRequest: false, reported: .working) == .working)
        #expect(PaneActivity(pane: snapshot.panes[1], agent: nil, hasPendingRequest: false, reported: .working) == .shell)
    }
}

@Suite struct ShellKeyBindingsTests {
    private let prefix = KeyChord(.character("b"), modifiers: .ctrl)
    private var keymap: Keymap {
        Keymap(
            prefix: prefix,
            bindings: [
                .newTab: [.afterPrefix(KeyChord(.character("c"))), .direct(KeyChord(.character("t"), modifiers: [.ctrl, .shift]))],
                .switchTab(2): [.afterPrefix(KeyChord(.character("2")))],
                .help: [.afterPrefix(KeyChord(.character("?")))],
                .clearPane: [.direct(KeyChord(.character("l"), modifiers: [.ctrl, .shift]))],
                .zoom: [.direct(KeyChord(.function(9))), .direct(KeyChord(.character("z"), modifiers: .super))],
                .closeTab: [.direct(KeyChord(.character("w"), modifiers: .super))],
            ]
        )
    }

    private func command(_ result: SequenceMatcher.Result) -> ShellCommand? {
        if case let .matched(shortcut) = result { ShellCommand(shortcut.target) } else { nil }
    }

    @Test func matchesDirectChordsAndSequencesOfShellCommands() {
        var matcher = ShellKeyBindings(keymap: keymap).matcher()
        #expect(command(matcher.handle(KeyChord(.character("t"), modifiers: [.ctrl, .shift]))) == .newTab)
        #expect(command(matcher.handle(KeyChord(.character("z"), modifiers: .cmd))) == .toggleZoom)
        #expect(command(matcher.handle(KeyChord(.character("t"), modifiers: .cmd))) == .newTab)
        #expect(matcher.handle(prefix) == .pending)
        #expect(command(matcher.handle(KeyChord(.character("2")))) == .selectTabIndex(2))
    }

    @Test func leavesTuiOnlyKeysToTheTerminal() {
        var matcher = ShellKeyBindings(keymap: keymap).matcher()
        #expect(matcher.handle(KeyChord(.character("l"), modifiers: [.ctrl, .shift])) == .unmatched)
        // Herdr prefix mode swallows an unbound key; so does the app.
        #expect(matcher.handle(prefix) == .pending)
        #expect(matcher.handle(KeyChord(.character("?"))) == .cancelled)
    }

    @Test func prefixDisabledPassesPrefixOn() {
        var matcher = ShellKeyBindings(keymap: keymap, prefixEnabled: false).matcher()
        #expect(matcher.handle(prefix) == .unmatched)
    }

    @Test func nativeSessionsLeaveUnavailableTerminalCommandsUnbound() {
        let toggle = KeyChord(.character("t"), modifiers: [.cmd, .alt])
        let split = KeyChord(.function(8))
        let map = Keymap(prefix: prefix, bindings: [.newTab: [.direct(toggle)], .splitHorizontal: [.direct(split)]])
        let native = ShellKeyBindings(keymap: map, nativeSessions: true)
        var matcher = native.matcher()
        #expect(native.menuKeyEquivalent(for: .toggleChatTerminal) == nil)
        #expect(command(matcher.handle(toggle)) == .newTab)
        #expect(matcher.handle(split) == .unmatched)
        var original = ShellKeyBindings(keymap: map).matcher()
        #expect(command(original.handle(split)) == .herdrSplit(.down))
    }

    @Test func appShortcutsAreReserved() {
        let bindings = ShellKeyBindings(keymap: keymap)
        var matcher = bindings.matcher()
        #expect(matcher.handle(KeyChord(.character("w"), modifiers: .cmd)) == .unmatched)
        #expect(bindings.herdr.conflicts.contains { $0.contains("reserved") })
        #expect(bindings.menuKeyEquivalent(for: .closeSplit)?.description == "⌘W")
    }

    @Test func newSplitHasMenuChordAndAlternate() {
        let bindings = ShellKeyBindings(keymap: keymap)
        #expect(bindings.menuKeyEquivalent(for: .newSplit)?.description == "⌘\\")
        #expect(ShellKeyBindings.alternateAppCommand(for: KeyChord(.character("\\"), modifiers: [.cmd, .shift])) == .newSplit)
        #expect(ShellKeyBindings.alternateAppCommand(for: KeyChord(.character("\\"), modifiers: .cmd)) == nil)
        #expect(ShellKeyBindings.alternateAppCommand(for: KeyChord(.character("w"), modifiers: .cmd)) == nil)
    }

    @Test func menuPrefersAppThenDirectHerdrChordThenMacStandard() {
        let bindings = ShellKeyBindings(keymap: keymap)
        #expect(bindings.menuKeyEquivalent(for: .newTab)?.description == "⌃⇧T")
        #expect(bindings.menuKeyEquivalent(for: .toggleZoom)?.description == "⇧⌘↩")
        #expect(bindings.menuKeyEquivalent(for: .selectTabIndex(2))?.description == "⌘2")
        let literal = ShellKeyBindings(keymap: keymap, policy: .herdrOnly)
        #expect(literal.menuKeyEquivalent(for: .newTab)?.description == "⌃⇧T")
        #expect(literal.menuKeyEquivalent(for: .selectTabIndex(2)) == nil)
    }

    @Test func mapsHerdrActionsToShellCommands() {
        #expect(ShellCommand(.splitVertical) == .herdrSplit(.right))
        #expect(ShellCommand(.cyclePanePrevious) == .focusSplit(offset: -1))
        #expect(ShellCommand(.focusAgent(4)) == .selectAgentIndex(4))
        #expect(ShellCommand(.navigatePaneLeft) == nil)
        #expect(ShellCommand(.moveTabNext) == .moveTab(offset: 1))
        // The command bar replaces the sidebar filter as the picker of Herdr.
        #expect(ShellCommand(.workspacePicker) == .quickSwitch)
        #expect(ShellCommand(.goto) == .quickSwitch)
    }
}

@Suite struct TerminalLaunchTests {
    @Test func localShellPromptPreservesSourceAndDirectory() throws {
        let source = "printf '%s' 'a b' | wc -c\npwd"
        let prompt = try ShellPrompt(draft: "!" + source, directory: "/tmp/My Project")
        #expect(prompt.command == source)
        #expect(ShellPrompt.matches("  !pwd"))
        #expect(try ShellPrompt(draft: "\n  !echo hello  ", directory: "/tmp").command == "echo hello  ")
        #expect(prompt.directory == "/tmp/My Project")
        #expect(ShellPrompt.matches("![ -f ./Package.swift ] && echo found"))
        #expect(ShellPrompt.matches("![[ -d .git ]] && pwd"))
        #expect(!ShellPrompt.matches("![image](file.png)"))
        #expect(!ShellPrompt.matches("!= value"))
        #expect(!ShellPrompt.matches("please run !ls"))
        #expect(throws: (any Error).self) { try ShellPrompt(draft: "!  ", directory: "/tmp") }
        #expect(throws: (any Error).self) { try ShellPrompt(draft: "!pwd", directory: "") }
        #expect(throws: (any Error).self) { try ShellPrompt(draft: "!pwd\0ls", directory: "/tmp") }
    }

    @Test func externalShellOpensDirectoryAsOneArgument() {
        let path = "/work/it's a $(test)"
        let command = #"open -a Terminal "$1""#
        let custom = TerminalLaunchPlan.directory(path, app: "Other", ghostty: nil, command: command)
        #expect(custom == .run(executable: "/bin/sh", arguments: ["-c", command, "flock", path]))
        let ghostty = "/Applications/Ghostty.app"
        for (app, installed, expected) in [("", ghostty, ghostty), (" ", nil, "Terminal"), (" iTerm ", ghostty, "iTerm")] {
            let plan = TerminalLaunchPlan.directory(path, app: app, ghostty: installed)
            #expect(plan == .run(executable: "/usr/bin/open", arguments: ["-a", expected, path]))
        }
    }

    @Test func reusesRunningClientWhenAllowed() {
        let plan = TerminalLaunchPlan.make(settings: .init(), herdr: "/bin/herdr", ghostty: nil, clientHost: 42)
        #expect(plan == .activate(processID: 42))
        let fresh = TerminalLaunchPlan.make(
            settings: .init(reuseClient: false), herdr: "/bin/herdr", ghostty: "/Applications/Ghostty.app", clientHost: 42
        )
        #expect(fresh == .run(executable: "/usr/bin/open", arguments: ["-na", "/Applications/Ghostty.app", "--args", "-e", "/bin/herdr"]))
    }

    @Test func fallsBackToTerminalWithoutGhostty() {
        let plan = TerminalLaunchPlan.make(settings: .init(terminal: .ghostty), herdr: "/bin/herdr", ghostty: nil, clientHost: nil)
        #expect(plan == .run(executable: "/usr/bin/open", arguments: ["-a", "Terminal", "/bin/herdr"]))
    }

    @Test func customCommandQuotesHerdrPath() {
        let settings = TerminalLaunchSettings(terminal: .custom, customCommand: "open -na WezTerm --args start -- {command}")
        let plan = TerminalLaunchPlan.make(settings: settings, herdr: "/Users/a b/herdr", ghostty: nil, clientHost: nil)
        #expect(plan == .run(executable: "/bin/sh", arguments: ["-c", "open -na WezTerm --args start -- '/Users/a b/herdr'"]))
    }

    @Test func locatesClientHostAndSkipsServer() {
        let ps = """
            1 0 ?? /sbin/launchd
          900 1 ?? /Applications/Ghostty.app/Contents/MacOS/ghostty
          901 900 ttys000 /usr/bin/login
          902 901 ttys000 -fish
          903 902 ttys000 herdr
          950 1 ?? herdr
        """
        #expect(HerdrClientLocator.clientHost(processList: ps, appProcessIDs: [900]) == 900)
        #expect(HerdrClientLocator.clientHost(processList: ps, appProcessIDs: [1]) == nil)
        #expect(HerdrClientLocator.clientHost(processList: "950 1 ?? herdr", appProcessIDs: [1]) == nil)
    }
}

@Suite struct AppURLTests {
    @Test func nativeLinksUseStableSessionIDs() throws {
        let first = UUID().uuidString, second = UUID().uuidString
        let pane = PaneID(rawValue: "Flock/" + first)
        let link = try #require(URL(string: "flock://session/" + first.lowercased()))
        #expect(try AppURL(link, flock: true) == .open(pane))
        #expect(throws: AppURLError.self) { try AppURL(link) }
        #expect(try AppURL(URL(string: "flock://open?pane=Flock%2F" + first)!, flock: true) == .open(pane))
        let split = try #require(URL(string: "flock://split?panes=" + first + "," + second))
        #expect(try AppURL(split, flock: true) == .split([.init(pane: pane), .init(pane: PaneID(rawValue: "Flock/" + second))]))
        #expect(try AppURL(URL(string: "flock://settings?tab=statusline")!, flock: true) == .settings(.statusline))
        #expect(try AppURL(URL(string: "flock://settings?tab=storage")!, flock: true) == .settings(.storage))
        #expect(throws: AppURLError.invalidValue("tab", "storage")) { try parse("herdrview://settings?tab=storage") }
        #expect(throws: AppURLError.self) { try AppURL(URL(string: "flock://session/w1:p1")!, flock: true) }
    }

    private func parse(_ string: String) throws(AppURLError) -> AppURL { try AppURL(URL(string: string)!) }

    @Test func open() throws {
        #expect(try parse("herdrview://open?pane=w1:p2") == .open("w1:p2"))
        #expect(try parse("herdrview://open?pane=w1%3Ap2") == .open("w1:p2"))
        #expect(try parse("HERDRVIEW://Open?pane=w1:p2") == .open("w1:p2"))
        #expect(try parse("herdrview:open?pane=w1:p2") == .open("w1:p2"))
        #expect(throws: AppURLError.missingParameter("pane")) { try parse("herdrview://open") }
        #expect(throws: AppURLError.missingParameter("pane")) { try parse("herdrview://open?pane=") }
    }

    @Test func split() throws {
        #expect(try parse("herdrview://split?panes=w1:p1,w2:p4&mode=chat,terminal") == .split([
            .init(pane: "w1:p1", mode: .chat), .init(pane: "w2:p4", mode: .terminal),
        ]))
        // Missing modes default to chat.
        #expect(try parse("herdrview://split?panes=w1:p1,%20w1:p3&mode=terminal") == .split([
            .init(pane: "w1:p1", mode: .terminal), .init(pane: "w1:p3", mode: .chat),
        ]))
        #expect(throws: AppURLError.missingParameter("panes")) { try parse("herdrview://split?panes=,") }
        #expect(throws: AppURLError.invalidValue("mode", "grid")) { try parse("herdrview://split?panes=w1:p1&mode=grid") }
        #expect(throws: AppURLError.invalidValue("mode", "chat,chat")) {
            try parse("herdrview://split?panes=w1:p1&mode=chat,chat")
        }
    }

    @Test func settingsAndErrors() throws {
        #expect(try parse("herdrview://settings") == .settings(nil))
        #expect(try parse("herdrview://settings?tab=Shortcuts") == .settings(.shortcuts))
        #expect(try parse("herdrview://settings?tab=statusline") == .settings(.statusline))
        #expect(throws: AppURLError.invalidValue("tab", "colors")) { try parse("herdrview://settings?tab=colors") }
        #expect(throws: AppURLError.unknownAction("close")) { try parse("herdrview://close?pane=w1:p1") }
        #expect(throws: AppURLError.notAppURL("https://example.com")) { try parse("https://example.com") }
    }

    @Test func layoutFromColumns() {
        let layout = SplitLayout(columns: [("w1:p1", .chat), ("w1:p2", .terminal), ("w1:p1", .terminal)])
        #expect(layout.splits.map(\.pane) == ["w1:p1", "w1:p2"])
        #expect(layout.splits.map(\.mode) == [.chat, .terminal])
        #expect(layout.focusedIndex == 0)
        #expect(SplitLayout(columns: []).splits.map(\.pane) == [nil])
    }
}

@Test func draftRestoresSessionAndNeverPersists() throws {
    var layout = SplitLayout(pane: "p1")
    layout.showDraft("w1")
    #expect(layout.focusedSplit.pane == nil)
    let restored = try JSONDecoder().decode(SplitLayout.self, from: JSONEncoder().encode(layout))
    #expect(restored.focusedSplit.pane == "p1")
    #expect(restored.focusedSplit.draftWorkspace == nil)
    layout.finishDraft("w1", session: nil)
    #expect(layout.focusedSplit.pane == "p1")
    layout.showDraft("w1")
    layout.reveal("p2")
    layout.finishDraft("w1", session: "late")
    #expect(layout.focusedSplit.pane == "p2")
}

@Test func draftFollowsItsSplitAcrossFocusAndCatalogChanges() {
    var layout = SplitLayout(pane: "p1")
    layout.showDraft("w1")
    layout.addSplit(showing: "p2")
    let other = layout.focused
    let remaining = PanePlace(pane: "p2", workspace: "w2")
    layout.replaceClosedPanes(previousOrder: [.init(pane: "p1", workspace: "w1"), remaining],
                              order: [remaining], openWorkspaces: ["w1", "w2"])
    #expect(layout.splits.first?.draftWorkspace == "w1")
    layout.finishDraft("w1", session: "created")
    #expect(layout.focused == other)
    #expect(layout.splits.first?.pane == "created")
    #expect(layout.splits.first?.landingWorkspace == nil)
}

@Test func switchingDraftTargetsTheOriginatingSplitAndPreservesCancel() {
    var layout = SplitLayout(pane: "p1")
    layout.showDraft("w1")
    let original = layout.focused
    layout.addSplit(showing: "p2")
    layout.switchDraft(in: original, to: "w2")
    #expect(layout.focused == original)
    #expect(layout.focusedSplit.draftWorkspace == "w2")
    layout.finishDraft("w2", session: nil)
    #expect(layout.focusedSplit.pane == "p1")
}

@Test func switchingToAnOpenDraftRestoresTheSourcePane() {
    var layout = SplitLayout(pane: "p1")
    layout.showDraft("w1")
    layout.addSplit(showing: "p2")
    layout.showDraft("w2")
    layout.switchDraft(in: layout.focused, to: "w1")
    #expect(layout.focusedSplit.draftWorkspace == "w1")
    #expect(layout.splits.last?.pane == "p2")
}

@Test func cancelDraftRemovesOnlyTheNewSplit() {
    var layout = SplitLayout(pane: "p1")
    layout.addSplit(showing: nil)
    layout.showDraft("w1", fillingNewSplit: true)
    layout.addSplit(showing: nil)
    layout.showDraft("w1", fillingNewSplit: true)
    #expect(layout.splits.count == 2)
    layout.finishDraft("w1", session: nil)
    #expect(layout.splits.count == 1)
    #expect(layout.focusedSplit.pane == "p1")
}

@Suite struct SessionFolderTests {
    @Test func activityUsesGitPhysicalPaths() {
        #expect(SessionFolders.canonical("/tmp") == "/private/tmp")
        #expect(SessionFolders.canonical("/private/tmp") == "/private/tmp")
    }

    @Test func recentWorktreesExcludeSessionAndMatchDeepestRoot() {
        let listing = [
            "worktree /project\0HEAD 123\0branch refs/heads/main",
            "worktree /project/.claude/worktrees/test\0HEAD 456\0branch refs/heads/fix/test",
            "worktree /other path\0HEAD 456\0detached",
            "worktree /project/removed\0HEAD 789\0detached\0prunable missing",
        ].joined(separator: "\0\0") + "\0\0"
        let linked = "/project/.claude/worktrees/test"
        let activity = ["/other path/lib", linked + "/src", "/project/src", "/removed", linked, "/other path"]
        #expect(SessionFolders.matching(porcelain: listing, directories: activity, excluding: "/project/src") == [
            .init(path: "/other path", branch: nil), .init(path: linked, branch: "fix/test"),
        ])
        #expect(SessionFolders.matching(porcelain: listing, directories: activity, excluding: linked) == [
            .init(path: "/other path", branch: nil), .init(path: "/project", branch: "main"),
        ])
        #expect(SessionFolders.matching(porcelain: listing, directories: ["/project/removed/src"], excluding: linked).isEmpty)
        #expect(SessionFolders.matching(porcelain: listing, directories: ["/project-two"], excluding: linked).isEmpty)
    }

    @Test func displaysProjectRelativeFoldersWithComponentBoundaries() {
        #expect(SessionFolders.displayPath("/code/app", relativeTo: "/code/app") == "app")
        #expect(SessionFolders.displayPath("/code/app/.claude/topic", relativeTo: "/code/app") == ".claude/topic")
        #expect(SessionFolders.displayPath("/code/app-other", relativeTo: "/code/app") == "/code/app-other")
    }
}
