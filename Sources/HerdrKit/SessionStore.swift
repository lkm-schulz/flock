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
    var sidebarOrder: SidebarOrder { get }
    var manuallyUnread: Set<PaneID> { get }
    /// Status of panes whose agent does upkeep of its own, as if it didn't. Alerts ignore the upkeep.
    var restingStatuses: [PaneID: AgentStatus] { get }
    /// Panes whose agent system sleep paused, until the user resumes it.
    var pausedPanes: Set<PaneID> { get }
    /// Panes whose agent runs with settings that changed since its start and apply after a reload.
    var outdatedSettings: Set<PaneID> { get }
    func agent(in pane: PaneID) -> Agent?
    var connection: HerdrConnectionState { get }
    func run() async
    func refresh() async
}

public extension HerdrSessionStore {
    var sidebarOrder: SidebarOrder { SidebarOrder(snapshot) }
    var manuallyUnread: Set<PaneID> { [] }
    var restingStatuses: [PaneID: AgentStatus] { [:] }
    var pausedPanes: Set<PaneID> { [] }
    var outdatedSettings: Set<PaneID> { [] }
}

/// Sidebar menu commands depend on order and membership, independent of titles and agent activity.
public struct SidebarOrder: Sendable, Equatable {
    public let workspaces: [WorkspaceID]
    public let tabs: [WorkspaceID: [TabID]]
    public let panes: [TabID: [PaneID]]

    public init(_ snapshot: SessionSnapshot) {
        workspaces = snapshot.orderedWorkspaces.map(\.id)
        tabs = Dictionary(grouping: snapshot.tabs, by: \.workspaceID).mapValues { $0.map(\.id) }
        panes = Dictionary(grouping: snapshot.panes, by: \.tabID).mapValues { group in
            guard let first = group.first, group.count > 1 else { return group.map(\.id) }
            return snapshot.panes(in: first.tabID).map(\.id)
        }
    }

    public var orderedPanes: [PaneID] {
        workspaces.flatMap { tabs[$0] ?? [] }.flatMap { panes[$0] ?? [] }
    }
}
