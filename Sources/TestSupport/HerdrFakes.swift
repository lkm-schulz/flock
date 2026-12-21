import Foundation
import HerdrKit
import Observation
import Synchronization

/// Scripted `HerdrTransport`: replies come from `handler`, events from `emit`. Records every request.
public final class FakeHerdrTransport: HerdrTransport {
    public struct Request: Sendable, Hashable {
        public var method: String
        public var params: JSONValue
    }

    public typealias Handler = @Sendable (Request) async throws -> JSONValue

    private let state: Mutex<(requests: [Request], handler: Handler)>
    private let events = Broadcast<HerdrRawEvent>()
    private let subscribeError: HerdrError?
    private let subscribed = Mutex<[[HerdrSubscription]]>([])

    /// `subscribeError` makes `subscribe` throw (e.g. `.unavailable` to model a missing socket).
    /// The default handler answers `ping` with `Fixtures.pingResult`, `session.snapshot` with `snapshot` and everything
    /// else with `null`.
    public init(snapshot: JSONValue = Fixtures.snapshotResult, subscribeError: HerdrError? = nil) {
        self.subscribeError = subscribeError
        state = Mutex(([], { request in Self.defaultReply(request, snapshot: snapshot) }))
    }

    /// Reply of the default handler; custom handlers fall back to it for methods they do not script.
    public static func defaultReply(_ request: Request, snapshot: JSONValue = Fixtures.snapshotResult) -> JSONValue {
        switch request.method {
        case "ping": Fixtures.pingResult
        case "session.snapshot": snapshot
        default: .null
        }
    }

    public var requests: [Request] { state.withLock { $0.requests } }

    /// Replaces the reply handler; an `async` handler may suspend to hold a reply back.
    public func setHandler(_ handler: @escaping Handler) {
        state.withLock { $0.handler = handler }
    }

    /// Delivers an event to every live subscription.
    public func emit(_ event: HerdrRawEvent) { events.send(event) }

    /// Fails every live subscription, e.g. with `HerdrError.transport` to model a dropped socket.
    public func dropSubscriptions(_ error: HerdrError) { events.finish(throwing: error) }

    public var subscriberCount: Int { events.subscriberCount }

    /// Subscription lists passed to `subscribe`, oldest first.
    public var subscriptions: [[HerdrSubscription]] { subscribed.withLock { $0 } }

    public func request(method: String, params: JSONValue) async throws -> JSONValue {
        let request = Request(method: method, params: params)
        let handler = state.withLock { state in
            state.requests.append(request)
            return state.handler
        }
        return try await handler(request)
    }

    public func subscribe(_ subscriptions: [HerdrSubscription]) async throws -> AsyncThrowingStream<HerdrRawEvent, Error> {
        subscribed.withLock { $0.append(subscriptions) }
        if let subscribeError { throw subscribeError }
        return events.stream()
    }
}

/// `HerdrCommands` recording every call; `failure` makes every call throw.
public final class FakeHerdrCommands: HerdrCommands {
    public enum Call: Sendable, Hashable {
        case prompt(String, PaneID)
        case sendText(String, PaneID)
        case sendKeys([PaneKey], PaneID)
        case focusWorkspace(WorkspaceID), focusTab(TabID), focusPane(PaneID), markSeen(PaneID)
        case createWorkspace(cwd: String?, label: String?, focus: Bool)
        case renameWorkspace(WorkspaceID, String), closeWorkspace(WorkspaceID), moveWorkspace(WorkspaceID, Int)
        case createTab(WorkspaceID, cwd: String?, label: String?, focus: Bool)
        case renameTab(TabID, String), closeTab(TabID), moveTab(TabID, Int)
        case splitPane(PaneID, SplitDirection, ratio: Double?, cwd: String?, focus: Bool)
        case renamePane(PaneID, String?), closePane(PaneID), swapPanes(PaneID, PaneID)
        case showNotification(title: String, body: String?, HerdrNotificationPosition?, HerdrNotificationSound?)
    }

    private let state = Mutex<(calls: [Call], failure: HerdrError?, counter: Int)>(([], nil, 0))

    public init(failure: HerdrError? = nil) {
        state.withLock { $0.failure = failure }
    }

    public var calls: [Call] { state.withLock { $0.calls } }

    public func setFailure(_ failure: HerdrError?) { state.withLock { $0.failure = failure } }

    @discardableResult
    private func record(_ call: Call) throws -> Int {
        try state.withLock { state in
            state.calls.append(call)
            if let failure = state.failure { throw failure }
            state.counter += 1
            return state.counter
        }
    }

    public func prompt(_ text: String, to pane: PaneID) async throws { try record(.prompt(text, pane)) }
    public func sendText(_ text: String, to pane: PaneID) async throws { try record(.sendText(text, pane)) }
    public func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws { try record(.sendKeys(keys, pane)) }
    public func focus(workspace: WorkspaceID) async throws { try record(.focusWorkspace(workspace)) }
    public func focus(tab: TabID) async throws { try record(.focusTab(tab)) }
    public func focus(pane: PaneID) async throws { try record(.focusPane(pane)) }
    public func markSeen(pane: PaneID) async throws { try record(.markSeen(pane)) }

    public func createWorkspace(cwd: String?, label: String?, focus: Bool) async throws -> CreatedWorkspace {
        let n = try record(.createWorkspace(cwd: cwd, label: label, focus: focus))
        return CreatedWorkspace(workspace: WorkspaceID(rawValue: "fw\(n)"), tab: TabID(rawValue: "fw\(n):t1"), rootPane: PaneID(rawValue: "fw\(n):p1"))
    }

    public func renameWorkspace(_ workspace: WorkspaceID, to label: String) async throws {
        try record(.renameWorkspace(workspace, label))
    }

    public func closeWorkspace(_ workspace: WorkspaceID) async throws { try record(.closeWorkspace(workspace)) }
    public func moveWorkspace(_ workspace: WorkspaceID, to insertIndex: Int) async throws {
        try record(.moveWorkspace(workspace, insertIndex))
    }

    public func createTab(in workspace: WorkspaceID, cwd: String?, label: String?, focus: Bool) async throws -> CreatedTab {
        let n = try record(.createTab(workspace, cwd: cwd, label: label, focus: focus))
        return CreatedTab(tab: TabID(rawValue: "\(workspace.rawValue):ft\(n)"), rootPane: PaneID(rawValue: "\(workspace.rawValue):fp\(n)"))
    }

    public func renameTab(_ tab: TabID, to label: String) async throws { try record(.renameTab(tab, label)) }
    public func closeTab(_ tab: TabID) async throws { try record(.closeTab(tab)) }
    public func moveTab(_ tab: TabID, to insertIndex: Int) async throws { try record(.moveTab(tab, insertIndex)) }

    public func splitPane(_ pane: PaneID, direction: SplitDirection, ratio: Double?, cwd: String?, focus: Bool) async throws
        -> PaneID {
        let n = try record(.splitPane(pane, direction, ratio: ratio, cwd: cwd, focus: focus))
        return PaneID(rawValue: "\(pane.rawValue)-split\(n)")
    }

    public func renamePane(_ pane: PaneID, to label: String?) async throws { try record(.renamePane(pane, label)) }
    public func closePane(_ pane: PaneID) async throws { try record(.closePane(pane)) }
    public func swapPanes(_ source: PaneID, _ target: PaneID) async throws { try record(.swapPanes(source, target)) }

    public func showNotification(
        title: String, body: String?, position: HerdrNotificationPosition?, sound: HerdrNotificationSound?
    ) async throws {
        try record(.showNotification(title: title, body: body, position, sound))
    }
}

/// `HerdrSessionStore` whose state tests and previews set directly. `run()` waits until cancelled; `refresh()` counts
/// the call in `refreshes` and runs `onRefresh`, which stands for the snapshot the server returns.
@MainActor @Observable
public final class FakeHerdrSessionStore: HerdrSessionStore {
    public var snapshot: SessionSnapshot {
        didSet { paneAgents.update(snapshot) }
    }
    @ObservationIgnored private let paneAgents: PaneAgents
    public var connection: HerdrConnectionState
    public private(set) var refreshes = 0
    public var onRefresh: (@MainActor (FakeHerdrSessionStore) -> Void)?

    public init(snapshot: SessionSnapshot = Fixtures.snapshot, connection: HerdrConnectionState = .live) {
        self.snapshot = snapshot
        self.connection = connection
        paneAgents = PaneAgents(snapshot)
    }

    public func agent(in pane: PaneID) -> Agent? { paneAgents.agent(in: pane) }

    public func run() async {
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    public func refresh() async {
        refreshes += 1
        onRefresh?(self)
    }
}

/// Scripted `PaneScreenReader`: returns `text` for every pane; records each read.
public final class FakePaneScreenReader: PaneScreenReader {
    private let state = Mutex<(text: String, reads: [PaneID])>(("", []))

    public init(text: String = "") {
        state.withLock { $0.text = text }
    }

    public var reads: [PaneID] { state.withLock { $0.reads } }

    public func setText(_ text: String) {
        state.withLock { $0.text = text }
    }

    public func visibleText(of pane: PaneID, lines: Int) async throws -> String {
        state.withLock { state in
            state.reads.append(pane)
            return state.text
        }
    }
}
