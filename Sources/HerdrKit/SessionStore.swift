import Foundation
import Observation
import PerfKit

/// Health of the store's link to Herdr.
public enum HerdrConnectionState: Sendable, Hashable {
    case connecting
    /// Snapshot loaded and event stream running.
    case live
    /// Herdr unreachable; `snapshot` keeps the last known state. Retries continue in the background.
    case failed(reason: String)
}

/// Observable current state of one Herdr session, kept in sync with the server.
///
/// Contract:
/// - Isolation: `@MainActor`; SwiftUI reads `snapshot` and `connection` directly and observation tracks them.
/// - `snapshot` is always a complete, internally consistent `SessionSnapshot` (initially `.empty`); it changes only by
///   whole-value assignment on the main actor, after a server snapshot or after an event was reconciled.
/// - Ordering: events are applied in server order. After `events_lost`, a dropped connection, or an event the reducer
///   cannot apply, the store replaces `snapshot` with a fresh `session.snapshot`.
/// - Staleness: Herdr emits no event for pane renames or layout resizes (terminal or sidebar width), so `Pane.label`
///   and layout geometry lag until the next snapshot. Between the events of one change (e.g. `pane_created` before
///   its `layout_updated`), `snapshot` can briefly hold a pane without a layout frame.
/// - `refresh()` loads a fresh `session.snapshot` while the store is `.live`, for state without events (call it when
///   the app becomes active or a view starts to depend on geometry). Concurrent calls share one request; a failed or
///   skipped refresh leaves `snapshot` and `connection` unchanged, since `run()` owns reconnection. Events applied
///   while the request is in flight are replayed onto the reply, so a refresh never rolls state back.
/// - Compatibility: each connection starts with `ping`; a server whose API protocol differs from
///   `HerdrClient.protocolVersion` puts the store in `.failed` with `HerdrError.incompatible` as reason (retried).
/// - Lifecycle: `run()` connects, keeps the state current and reconnects with backoff until the calling task is
///   cancelled; it never throws. Call it once per store (e.g. from a root `.task`); a second concurrent call is a
///   programming error.
/// - Mutations go through `HerdrCommands`; their effect arrives here via events.
/// - `agent(in:)` is `snapshot.agent(in:)`, observed per pane (`PaneAgents`): a view showing one pane reads it instead of
///   `snapshot`, so a change of another pane does not update the view.
@MainActor
public protocol HerdrSessionStore: AnyObject, Observable, Sendable {
    var snapshot: SessionSnapshot { get }
    var manuallyUnread: Set<PaneID> { get }
    func agent(in pane: PaneID) -> Agent?
    var connection: HerdrConnectionState { get }
    func run() async
    func refresh() async
}

public extension HerdrSessionStore {
    var manuallyUnread: Set<PaneID> { [] }
}

/// `HerdrSessionStore` on a `HerdrClient`.
///
/// One sync cycle: `ping` (protocol check), subscribe (session events plus agent status of every known pane), load `session.snapshot`, then
/// reduce events. A pane the subscription does not watch yet starts a new cycle at once, without backoff, because
/// Herdr only reports agent status per pane. A failed cycle sets `.failed` and retries after a backoff that doubles
/// from `retryDelay` up to `maxBackoff`.
@MainActor @Observable
public final class LiveHerdrSessionStore: HerdrSessionStore {
    public private(set) var snapshot: SessionSnapshot = .empty {
        didSet {
            Perf.event("herdr.snapshot.replaced", .herdr, units: snapshot.panes.count)
            paneAgents.update(snapshot)
        }
    }
    public private(set) var connection: HerdrConnectionState = .connecting

    @ObservationIgnored private let paneAgents = PaneAgents()
    @ObservationIgnored private let client: HerdrClient
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private let maxBackoff: Duration
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    /// Events applied while a refresh request is in flight; nil when none is.
    @ObservationIgnored private var eventsDuringRefresh: [HerdrEvent]?
    /// Count of snapshots loaded by the sync cycle; a refresh that overlaps a load is dropped.
    @ObservationIgnored private var loads = 0

    public init(client: HerdrClient, retryDelay: Duration = .milliseconds(500), maxBackoff: Duration = .seconds(10)) {
        self.client = client
        self.retryDelay = retryDelay
        self.maxBackoff = maxBackoff
    }

    public func agent(in pane: PaneID) -> Agent? { paneAgents.agent(in: pane) }

    public func run() async {
        var backoff = retryDelay
        while !Task.isCancelled {
            do {
                try await syncCycle(backoff: &backoff)
                continue
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                connection = .failed(reason: error.localizedDescription)
            }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, maxBackoff)
        }
    }

    public func refresh() async {
        if let refreshing { return await refreshing.value }
        guard connection == .live else { return }
        let task = Task { [client] in
            let interval = Perf.begin("herdr.snapshot.refresh", .herdr)
            defer { Perf.end(interval) }
            let generation = loads
            eventsDuringRefresh = []
            defer { eventsDuringRefresh = nil }
            guard var next = try? await client.snapshot(), connection == .live, loads == generation else { return }
            // The reply may predate events applied meanwhile; the reducer is idempotent, so replaying them is safe.
            for event in eventsDuringRefresh ?? [] {
                guard case let .applied(reduced) = SessionReducer.reduce(next, event) else { return }
                next = reduced
            }
            if next != snapshot { snapshot = next }
        }
        refreshing = task
        await task.value
        refreshing = nil
    }

    /// Runs until the event stream fails (throws) or an unwatched pane appears (returns). Resets `backoff` once live.
    private func syncCycle(backoff: inout Duration) async throws {
        let server = try await client.ping()
        guard server.protocolVersion == HerdrClient.protocolVersion else {
            throw HerdrError.incompatible(version: server.version, protocolVersion: server.protocolVersion)
        }
        var watched = Set(snapshot.panes.map(\.id))
        let events = try await client.events(HerdrSubscription.session(watching: watched.sorted()))
        try await load()
        backoff = retryDelay
        func watchesAllPanes() -> Bool {
            watched.formIntersection(snapshot.panes.map(\.id))
            return watched.count == snapshot.panes.count
        }
        guard watchesAllPanes() else { return }
        for try await event in events {
            let reducing = Perf.begin("herdr.event.reduce", .herdr)
            let reduced = SessionReducer.reduce(snapshot, event)
            switch reduced {
            case let .applied(next): if next != snapshot { snapshot = next }
            case .needsResync: break
            }
            Perf.end(reducing)
            if case .needsResync = reduced {
                Perf.event("herdr.event.resync", .herdr)
                try await load()
            }
            eventsDuringRefresh?.append(event)
            guard watchesAllPanes() else { return }
        }
        throw HerdrError.transport("event stream ended")
    }

    private func load() async throws {
        loads += 1
        let interval = Perf.begin("herdr.snapshot.load", .herdr)
        defer { Perf.end(interval) }
        let next = try await client.snapshot()
        if next != snapshot { snapshot = next }
        connection = .live
    }
}
