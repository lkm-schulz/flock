import Foundation

/// One `events.subscribe` subscription. `type` uses the dotted subscription name (`workspace.created`); delivered events
/// use underscores (`workspace_created`).
public struct HerdrSubscription: Sendable, Hashable, Codable {
    public var type: String
    /// Required by parameterised types (`pane.agent_status_changed`, `pane.scroll_changed`, `pane.output_matched`).
    public var paneID: PaneID?

    public init(_ type: String, pane: PaneID? = nil) {
        self.type = type
        paneID = pane
    }

    enum CodingKeys: String, CodingKey { case type, paneID = "pane_id" }

    /// Every unparameterised subscription that changes `SessionSnapshot` state, in causal order.
    ///
    /// Herdr delivers the events of one change in the order of this list, not in the order they happened (verified on
    /// herdr 0.9.5). Creations come first, then updates, layout, focus, and closes last, so a reducer always sees a
    /// parent before its children and a layout before the focus that refers to it.
    public static let sessionState: [HerdrSubscription] = [
        "workspace.created", "worktree.created", "worktree.opened", "tab.created", "pane.created", "workspace.updated",
        "workspace.metadata_updated", "workspace.renamed", "workspace.moved", "workspace.reordered", "tab.renamed",
        "tab.moved", "pane.updated", "pane.agent_detected", "pane.moved", "layout.updated", "workspace.focused",
        "tab.focused", "pane.focused", "pane.exited", "pane.closed", "tab.closed", "workspace.closed",
        "worktree.removed",
    ].map { HerdrSubscription($0) }

    /// Agent status changes of one pane. Herdr has no session-wide subscription for them, and most status changes
    /// (working, done, idle, blocked) arrive only through this one.
    public static func agentStatus(pane: PaneID) -> HerdrSubscription {
        HerdrSubscription("pane.agent_status_changed", pane: pane)
    }

    /// `sessionState` plus `agentStatus(pane:)` for each of `panes`.
    public static func session(watching panes: some Sequence<PaneID>) -> [HerdrSubscription] {
        sessionState + panes.map(agentStatus(pane:))
    }
}

/// An event as delivered on the wire: `{"event": name, "data": {...}}`.
public struct HerdrRawEvent: Sendable, Hashable {
    /// Underscored event name, e.g. `workspace_created`; `events_lost` when the server dropped events.
    public var name: String
    public var data: JSONValue

    public init(name: String, data: JSONValue) {
        self.name = name
        self.data = data
    }

    public static let eventsLostName = "events_lost"
}

/// Typed Herdr event. Payloads follow the `event` schema root of `herdr api schema --json`.
public enum HerdrEvent: Sendable, Hashable {
    /// Created, updated, metadata updated, or worktree opened for this workspace.
    case workspaceUpserted(Workspace)
    case workspaceClosed(WorkspaceID)
    case workspaceRenamed(WorkspaceID, label: String)
    /// Full workspace list after a move or reorder.
    case workspacesReordered([Workspace])
    case workspaceFocused(WorkspaceID)
    case tabUpserted(Tab)
    case tabClosed(TabID, workspace: WorkspaceID)
    case tabRenamed(TabID, label: String)
    /// Full tab list of one workspace after a move.
    case tabsReordered(WorkspaceID, [Tab])
    case tabFocused(TabID, workspace: WorkspaceID)
    /// Created or updated.
    case paneUpserted(Pane)
    case paneClosed(PaneID)
    case paneFocused(PaneID, workspace: WorkspaceID)
    /// Pane moved; it now has a new ID (`pane.id`).
    case paneMoved(from: PaneID, to: Pane)
    case paneExited(PaneID)
    case paneAgentDetected(PaneID, agent: String?)
    case agentStatusChanged(PaneID, status: AgentStatus)
    case layoutUpdated(TabLayout)
    /// The subscription fell behind; the consumer must resync with `session.snapshot`.
    case eventsLost
    /// Event this client does not model (e.g. worktree events, future kinds). Consumers resync or ignore.
    case unknown(name: String)

    /// Decodes a wire event. Unknown names map to `.unknown`; a known name with a malformed payload throws
    /// `HerdrError.decoding`.
    public init(_ raw: HerdrRawEvent) throws {
        let data = raw.data
        func field<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            guard let value = data[key] else { throw HerdrError.decoding("\(raw.name): missing \(key)") }
            do { return try value.decode(type) } catch {
                throw HerdrError.decoding("\(raw.name).\(key): \(error)")
            }
        }
        switch raw.name {
        case "workspace_created", "workspace_updated", "workspace_metadata_updated", "worktree_opened":
            self = try .workspaceUpserted(field("workspace", Workspace.self))
        case "workspace_closed":
            self = try .workspaceClosed(field("workspace_id", WorkspaceID.self))
        case "workspace_renamed":
            self = try .workspaceRenamed(field("workspace_id", WorkspaceID.self), label: field("label", String.self))
        case "workspace_moved", "workspace_reordered":
            self = try .workspacesReordered(field("workspaces", [Workspace].self))
        case "workspace_focused":
            self = try .workspaceFocused(field("workspace_id", WorkspaceID.self))
        case "tab_created":
            self = try .tabUpserted(field("tab", Tab.self))
        case "tab_closed":
            self = try .tabClosed(field("tab_id", TabID.self), workspace: field("workspace_id", WorkspaceID.self))
        case "tab_renamed":
            self = try .tabRenamed(field("tab_id", TabID.self), label: field("label", String.self))
        case "tab_moved":
            self = try .tabsReordered(field("workspace_id", WorkspaceID.self), field("tabs", [Tab].self))
        case "tab_focused":
            self = try .tabFocused(field("tab_id", TabID.self), workspace: field("workspace_id", WorkspaceID.self))
        case "pane_created", "pane_updated":
            self = try .paneUpserted(field("pane", Pane.self))
        case "pane_closed":
            self = try .paneClosed(field("pane_id", PaneID.self))
        case "pane_focused":
            self = try .paneFocused(field("pane_id", PaneID.self), workspace: field("workspace_id", WorkspaceID.self))
        case "pane_moved":
            self = try .paneMoved(from: field("previous_pane_id", PaneID.self), to: field("pane", Pane.self))
        case "pane_exited":
            self = try .paneExited(field("pane_id", PaneID.self))
        case "pane_agent_detected":
            self = try .paneAgentDetected(field("pane_id", PaneID.self), agent: data["agent"]?.stringValue)
        // Delivered with the dotted subscription name on herdr 0.9.5; the underscored name is the documented one.
        case "pane.agent_status_changed", "pane_agent_status_changed":
            self = try .agentStatusChanged(field("pane_id", PaneID.self), status: field("agent_status", AgentStatus.self))
        case "layout_updated":
            self = try .layoutUpdated(field("layout", TabLayout.self))
        case HerdrRawEvent.eventsLostName:
            self = .eventsLost
        default:
            self = .unknown(name: raw.name)
        }
    }
}
