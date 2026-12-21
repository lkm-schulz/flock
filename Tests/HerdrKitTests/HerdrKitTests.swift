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

    @Test func visibleTextReadsPlainScreen() async throws {
        let transport = FakeHerdrTransport()
        transport.setHandler { request in
            request.method == "pane.read" ? ["read": ["text": "Rewind\n> one"]] : .null
        }
        let text = try await HerdrClient(transport: transport).visibleText(of: PaneID(rawValue: "w1:p1"), lines: 40)
        #expect(text == "Rewind\n> one")
        let request = try #require(transport.requests.last)
        #expect(request.params == ["pane_id": "w1:p1", "source": "visible", "lines": 40, "strip_ansi": true])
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

@MainActor @Suite struct SessionStoreTests {
    private func makeStore(_ transport: FakeHerdrTransport) -> LiveHerdrSessionStore {
        LiveHerdrSessionStore(client: HerdrClient(transport: transport), retryDelay: .milliseconds(10), maxBackoff: .milliseconds(20))
    }

    private func snapshotCount(_ transport: FakeHerdrTransport) -> Int {
        transport.requests.filter { $0.method == "session.snapshot" }.count
    }

    /// The first cycle knew no panes, so a second cycle subscribes and loads a snapshot before events flow.
    private func waitUntilSecondCycleLive(_ store: LiveHerdrSessionStore, _ transport: FakeHerdrTransport) async throws {
        try await waitUntil {
            transport.subscriptions.count == 2 && transport.subscriberCount == 1 && snapshotCount(transport) == 2
                && store.connection == .live
        }
    }

    @Test func watchesAgentStatusOfEveryPane() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        let expected = HerdrSubscription.session(watching: Fixtures.snapshot.panes.map(\.id).sorted())
        try await waitUntil { store.connection == .live && transport.subscriptions.last == expected }
        // The first cycle knew no panes; its subscription ends when the second cycle starts.
        try await waitUntil { transport.subscriberCount == 1 }
        #expect(store.snapshot == Fixtures.snapshot)
    }

    @Test func appliesEventsWithoutSnapshot() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        let before = snapshotCount(transport)
        transport.emit(HerdrRawEvent(name: "pane_focused", data: ["pane_id": "w1:p1", "workspace_id": "w1"]))
        try await waitUntil { store.snapshot.focusedPaneID == PaneID(rawValue: "w1:p1") }
        #expect(store.snapshot.focusedTabID == TabID(rawValue: "w1:t1"))
        #expect(snapshotCount(transport) == before)
    }

    @Test func resyncsWhenEventsWereLost() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        let before = snapshotCount(transport)
        transport.emit(HerdrRawEvent(name: HerdrRawEvent.eventsLostName, data: [:]))
        try await waitUntil { snapshotCount(transport) == before + 1 }
    }

    @Test func resubscribesForNewPane() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        var pane = try #require(Fixtures.snapshot.pane(PaneID(rawValue: "w1:p1")))
        pane.id = PaneID(rawValue: "w1:p7")
        transport.emit(HerdrRawEvent(name: "pane_created", data: ["pane": try JSONValue(encoding: pane)]))
        try await waitUntil { transport.subscriptions.count == 3 }
        #expect(transport.subscriptions.last?.contains(.agentStatus(pane: PaneID(rawValue: "w1:p7"))) == true)
        #expect(store.connection == .live)
    }

    @Test func refreshLoadsStateWithoutEvents() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        // A layout resize emits no event; only a new snapshot shows it.
        let resized = try JSONValue.parse(Data(Fixtures.snapshotJSON.replacingOccurrences(of: "\"width\":80", with: "\"width\":120").utf8))
        transport.setHandler { request in request.method == "session.snapshot" ? resized : .null }
        await store.refresh()
        #expect(store.snapshot.layout(of: TabID(rawValue: "w1:t1"))?.area.width == 120)

        transport.setHandler { _ in throw HerdrError.unavailable("socket missing") }
        let before = store.snapshot
        await store.refresh()
        #expect(store.snapshot == before)
        #expect(store.connection == .live)
    }

    @Test func reportsFailureAndRetries() async throws {
        let transport = FakeHerdrTransport()
        transport.setHandler { _ in throw HerdrError.unavailable("socket missing") }
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntil { store.connection == .failed(reason: HerdrError.unavailable("socket missing").localizedDescription) }
        transport.setHandler { FakeHerdrTransport.defaultReply($0) }
        try await waitUntil { store.connection == .live }
    }

    @Test func refreshKeepsEventsAppliedWhileInFlight() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        // The refresh reply reflects server state from before the focus change below.
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        transport.setHandler { request in
            if request.method == "session.snapshot" { for await _ in gate { break } }
            return FakeHerdrTransport.defaultReply(request)
        }
        let before = snapshotCount(transport)
        let refresh = Task { await store.refresh() }
        try await waitUntil { snapshotCount(transport) == before + 1 }
        transport.emit(HerdrRawEvent(name: "pane_focused", data: ["pane_id": "w1:p1", "workspace_id": "w1"]))
        try await waitUntil { store.snapshot.focusedPaneID == PaneID(rawValue: "w1:p1") }
        open.yield()
        await refresh.value
        #expect(store.snapshot.focusedPaneID == PaneID(rawValue: "w1:p1"))
    }

    @Test func rejectsUnsupportedProtocol() async throws {
        let transport = FakeHerdrTransport()
        transport.setHandler { request in
            request.method == "ping" ? ["type": "pong", "version": "1.0.0", "protocol": 23] : FakeHerdrTransport.defaultReply(request)
        }
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        let expected = HerdrError.incompatible(version: "1.0.0", protocolVersion: 23).localizedDescription
        try await waitUntil { store.connection == .failed(reason: expected) }
        #expect(transport.requests.allSatisfy { $0.method == "ping" })
        #expect(expected.contains("23"))
    }

    @Test func reconnectsWhenStreamDrops() async throws {
        let transport = FakeHerdrTransport()
        let store = makeStore(transport)
        let run = Task { await store.run() }
        defer { run.cancel() }
        try await waitUntilSecondCycleLive(store, transport)
        transport.dropSubscriptions(.transport("event stream closed by server"))
        try await waitUntil { transport.subscriptions.count == 3 && store.connection == .live }
    }
}

@MainActor
func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("condition not met within \(timeout)")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct DisplayOrderTests {
    @Test func tabsFollowMovedOrderNotNumber() throws {
        // herdr 0.9.5 `tab_moved`: the list is in display order; `number` keeps the creation order.
        let snapshot = Fixtures.snapshot
        let workspace = WorkspaceID(rawValue: "w1")
        let moved = snapshot.tabs(in: workspace).reversed() as [HerdrKit.Tab]
        guard case let .applied(next) = SessionReducer.reduce(snapshot, .tabsReordered(workspace, moved)) else {
            Issue.record("tab move needs no resync")
            return
        }
        #expect(next.tabs(in: workspace).map(\.label) == ["claude", "shell"])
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
