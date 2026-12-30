import Foundation
@testable import HerdrKit
import Testing
import TestSupport

@Suite struct SnapshotDecodingTests {
    @Test func decodesFixture() throws {
        let snapshot = Fixtures.snapshot
        #expect(snapshot.protocolVersion == 22)
        #expect(snapshot.focusedPaneID == PaneID(rawValue: "w1:p2"))
        #expect(snapshot.tabs(in: WorkspaceID(rawValue: "w1")).map(\.label) == ["shell", "claude"])
        let agent = try #require(snapshot.agent(in: PaneID(rawValue: "w1:p2")))
        #expect(agent.status == .working)
        #expect(agent.session?.sessionID == "11111111-2222-3333-4444-555555555555")
        #expect(agent.stateChangeSeq == 7)
        #expect(snapshot.layout(of: TabID(rawValue: "w1:t1"))?.panes.count == 1)
    }
}

@Suite struct EventDecodingTests {
    @Test func decodesKnownEvent() throws {
        let raw = HerdrRawEvent(name: "pane_focused", data: ["pane_id": "w1:p1", "workspace_id": "w1"])
        #expect(try HerdrEvent(raw) == .paneFocused(PaneID(rawValue: "w1:p1"), workspace: WorkspaceID(rawValue: "w1")))
    }

    @Test func decodesDottedAgentStatusEvent() throws {
        // herdr 0.9.5 delivers this event under its subscription name.
        let raw = HerdrRawEvent(
            name: "pane.agent_status_changed",
            data: ["agent": "claude", "agent_status": "blocked", "pane_id": "w1:p2", "workspace_id": "w1"]
        )
        #expect(try HerdrEvent(raw) == .agentStatusChanged(PaneID(rawValue: "w1:p2"), status: .blocked))
    }

    @Test func keepsUnknownEventName() throws {
        #expect(try HerdrEvent(HerdrRawEvent(name: "plugin_ping", data: [:])) == .unknown(name: "plugin_ping"))
    }

    @Test func rejectsMalformedKnownEvent() {
        #expect(throws: HerdrError.self) { try HerdrEvent(HerdrRawEvent(name: "pane_focused", data: [:])) }
    }
}

@Suite struct ClientTests {
    @Test func splitSendsSocketParams() async throws {
        let transport = FakeHerdrTransport()
        transport.setHandler { request in
            request.method == "pane.split" ? ["pane": ["pane_id": "w1:p9"]] : .null
        }
        let pane = try await HerdrClient(transport: transport)
            .splitPane(PaneID(rawValue: "w1:p1"), direction: .down, ratio: nil, cwd: nil, focus: true)
        #expect(pane == PaneID(rawValue: "w1:p9"))
        let request = try #require(transport.requests.last)
        #expect(request.params["target_pane_id"] == "w1:p1")
        #expect(request.params["direction"] == "down")
    }

    @Test func reorderSendsSocketParams() async throws {
        let transport = FakeHerdrTransport()
        let client = HerdrClient(transport: transport)
        try await client.moveWorkspace(WorkspaceID(rawValue: "w4"), to: 0)
        try await client.moveTab(TabID(rawValue: "w1:t3"), to: 2)
        try await client.swapPanes(PaneID(rawValue: "w1:p1"), PaneID(rawValue: "w1:p5"))
        #expect(transport.requests.map(\.method) == ["workspace.move", "tab.move", "pane.swap"])
        #expect(transport.requests[0].params == ["workspace_id": "w4", "insert_index": 0])
        #expect(transport.requests[1].params == ["tab_id": "w1:t3", "insert_index": 2])
        #expect(transport.requests[2].params == ["source_pane_id": "w1:p1", "target_pane_id": "w1:p5"])
    }

    @Test func notificationOmitsUnsetOptions() async throws {
        let transport = FakeHerdrTransport()
        try await HerdrClient(transport: transport).showNotification(title: "Done", body: nil, position: .topRight, sound: nil)
        let request = try #require(transport.requests.last)
        #expect(request.method == "notification.show")
        #expect(request.params == ["title": "Done", "position": "top-right"])
    }
}

@Suite struct MarkSeenTests {
    private let pane = PaneID(rawValue: "w1:p2")
    /// Reply of Herdr 0.9.5 to a method it does not know (message shortened).
    private static let stockUnknown = HerdrError.server(
        code: "invalid_request",
        message: "invalid request: unknown variant `pane.mark_seen`, expected one of `ping`, `server.stop`"
    )

    /// Transport whose server lacks `pane.mark_seen` with `error`, else answers like the default fake.
    private func transport(rejecting error: HerdrError?) -> FakeHerdrTransport {
        let transport = FakeHerdrTransport()
        transport.setHandler { request in
            if request.method == "pane.mark_seen", let error { throw error }
            return FakeHerdrTransport.defaultReply(request)
        }
        return transport
    }

    @Test func usesMarkSeenWhenServerHasIt() async throws {
        let transport = transport(rejecting: nil)
        try await HerdrClient(transport: transport).markSeen(pane: pane)
        #expect(transport.requests.map(\.method) == ["pane.mark_seen"])
        #expect(transport.requests[0].params == ["pane_id": "w1:p2"])
    }

    @Test(arguments: [stockUnknown, .server(code: "unknown_method", message: "unknown method: pane.mark_seen")])
    func fallsBackToFocusOnceAndRemembers(_ rejection: HerdrError) async throws {
        let transport = transport(rejecting: rejection)
        let client = HerdrClient(transport: transport)
        try await client.markSeen(pane: pane)
        try await client.markSeen(pane: pane)
        #expect(transport.requests.map(\.method) == ["pane.mark_seen", "pane.focus", "pane.focus"])
        #expect(transport.requests[1].params == ["pane_id": "w1:p2"])
    }

    @Test func pingProbesAgain() async throws {
        let transport = transport(rejecting: Self.stockUnknown)
        let client = HerdrClient(transport: transport)
        try await client.markSeen(pane: pane)
        _ = try await client.ping()
        try await client.markSeen(pane: pane)
        #expect(transport.requests.map(\.method) == ["pane.mark_seen", "pane.focus", "ping", "pane.mark_seen", "pane.focus"])
    }

    @Test func otherErrorsSurfaceWithoutFallback() async throws {
        let notFound = HerdrError.server(code: "pane_not_found", message: "pane w1:p2 not found")
        let transport = transport(rejecting: notFound)
        let client = HerdrClient(transport: transport)
        await #expect(throws: notFound) { try await client.markSeen(pane: pane) }
        // An unrelated invalid request (bad params) is no missing method either.
        #expect(!HerdrError.server(code: "invalid_request", message: "invalid request: missing field `pane_id`")
            .isUnknownMethod("pane.mark_seen"))
        #expect(!Self.stockUnknown.isUnknownMethod("pane.focus"))
        #expect(transport.requests.map(\.method) == ["pane.mark_seen"])
    }
}

@Suite struct DisplayOrderTests {
    @Test func tabsFollowMovedOrderNotNumber() throws {
        // herdr 0.9.5 `tab_moved`: the list is in display order; `number` keeps the creation order.
        var snapshot = Fixtures.snapshot
        snapshot.tabs.reverse()
        #expect(snapshot.tabs(in: WorkspaceID(rawValue: "w1")).map(\.label) == ["claude", "shell"])
    }

    @Test func panesFollowLayoutOrder() throws {
        // `pane.swap` changes only the layout (`layout_updated`); the pane list keeps its order until a snapshot.
        var snapshot = Fixtures.snapshot
        var second = try #require(snapshot.pane(PaneID(rawValue: "w1:p1")))
        second.id = PaneID(rawValue: "w1:p3")
        snapshot.panes.append(second)
        let index = try #require(snapshot.layouts.firstIndex { $0.tabID == TabID(rawValue: "w1:t1") })
        let frame = snapshot.layouts[index].panes[0]
        snapshot.layouts[index].panes = [TabLayout.PaneFrame(paneID: second.id, focused: false, rect: frame.rect), frame]
        #expect(snapshot.panes(in: TabID(rawValue: "w1:t1")).map(\.id.rawValue) == ["w1:p3", "w1:p1"])
    }
}

@Suite struct AgentStatusTests {
    @Test func aggregatesMostUrgentStatus() {
        #expect(AgentStatus.aggregate([.idle, .done, .working]) == .done)
        #expect(AgentStatus.aggregate([.done, .blocked]) == .blocked)
        #expect(AgentStatus.aggregate([]) == .unknown)
    }
}
