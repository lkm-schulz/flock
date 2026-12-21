import Foundation

/// Result of applying one event to a snapshot.
public enum SessionReduction: Sendable, Hashable {
    case applied(SessionSnapshot)
    /// The event cannot be applied exactly; fetch a fresh `session.snapshot`.
    case needsResync
}

/// Pure event reconciliation: `SessionSnapshot` + `HerdrEvent` → next snapshot.
///
/// Contract:
/// - Deterministic and idempotent for events already reflected in the snapshot (events received between subscribing
///   and loading the snapshot are applied on top of it).
/// - Events must arrive in `HerdrSubscription.sessionState` order within one change (parents before children, layout
///   before focus, closes last), which is the order Herdr delivers them in.
/// - `.needsResync` whenever the event refers to state the snapshot lacks, or Herdr sends too little to derive the
///   next state: `events_lost`, unknown events, pane moves and exits, agent detection and release, closing the
///   focused pane or tab, closing the active tab of a workspace, and closing any workspace (Herdr renumbers the
///   remaining workspaces without an event).
/// - Derived fields are recomputed after every change: `focused` flags from the snapshot focus IDs, pane and tab
///   counts, and tab and workspace `agentStatus` (blocked > done > working > idle > unknown).
///
/// Known gaps, fixed by the next full snapshot: Herdr emits no event for a pane rename, so `Pane.label` changes only
/// arrive with the next `pane_updated` or snapshot; `Agent.name` is never part of an event.
public enum SessionReducer {
    public static func reduce(_ snapshot: SessionSnapshot, _ event: HerdrEvent) -> SessionReduction {
        var next = snapshot
        guard next.apply(event) else { return .needsResync }
        next.recomputeDerivedState()
        return .applied(next)
    }
}

private extension SessionSnapshot {
    /// Applies `event` in place; false when a resync is needed.
    mutating func apply(_ event: HerdrEvent) -> Bool {
        switch event {
        case let .workspaceUpserted(workspace):
            upsert(workspace, in: &workspaces)
            return true

        case let .workspaceClosed(id):
            return workspace(id) == nil

        case let .workspaceRenamed(id, label):
            guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return false }
            workspaces[index].label = label
            return true

        case let .workspacesReordered(list):
            guard Set(list.map(\.id)) == Set(workspaces.map(\.id)) else { return false }
            workspaces = list
            return true

        case let .workspaceFocused(id):
            guard let workspace = workspace(id) else { return false }
            focusedWorkspaceID = id
            focusedTabID = workspace.activeTabID
            focusedPaneID = layout(of: workspace.activeTabID)?.focusedPaneID
            return true

        case let .tabUpserted(tab):
            guard workspace(tab.workspaceID) != nil else { return false }
            upsert(tab, in: &tabs)
            return true

        case let .tabClosed(id, workspaceID):
            guard tab(id) != nil else { return true }
            guard focusedTabID != id, workspace(workspaceID)?.activeTabID != id else { return false }
            tabs.removeAll { $0.id == id }
            panes.removeAll { $0.tabID == id }
            agents.removeAll { $0.tabID == id }
            layouts.removeAll { $0.tabID == id }
            return true

        case let .tabRenamed(id, label):
            guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
            tabs[index].label = label
            return true

        case let .tabsReordered(workspaceID, list):
            guard workspace(workspaceID) != nil,
                  Set(list.map(\.id)) == Set(tabs.filter { $0.workspaceID == workspaceID }.map(\.id))
            else { return false }
            tabs.removeAll { $0.workspaceID == workspaceID }
            tabs += list
            return true

        case let .tabFocused(id, workspaceID):
            guard let tab = tab(id), tab.workspaceID == workspaceID,
                  let index = workspaces.firstIndex(where: { $0.id == workspaceID })
            else { return false }
            workspaces[index].activeTabID = id
            focusedWorkspaceID = workspaceID
            focusedTabID = id
            focusedPaneID = layout(of: id)?.focusedPaneID
            return true

        case let .paneUpserted(pane):
            guard tab(pane.tabID)?.workspaceID == pane.workspaceID else { return false }
            upsert(pane, in: &panes)
            return syncAgent(of: pane)

        case let .paneClosed(id):
            guard pane(id) != nil else { return true }
            guard focusedPaneID != id else { return false }
            panes.removeAll { $0.id == id }
            agents.removeAll { $0.id == id }
            for index in layouts.indices { layouts[index].panes.removeAll { $0.paneID == id } }
            return true

        case let .paneFocused(id, workspaceID):
            guard let pane = pane(id), pane.workspaceID == workspaceID,
                  let workspaceIndex = workspaces.firstIndex(where: { $0.id == workspaceID }),
                  let layoutIndex = layouts.firstIndex(where: { $0.tabID == pane.tabID })
            else { return false }
            layouts[layoutIndex].focusedPaneID = id
            workspaces[workspaceIndex].activeTabID = pane.tabID
            focusedWorkspaceID = workspaceID
            focusedTabID = pane.tabID
            focusedPaneID = id
            return true

        case let .agentStatusChanged(id, status):
            // Status events can outlive their pane (per-pane subscriptions race with closes); nothing to update then.
            guard let index = panes.firstIndex(where: { $0.id == id }) else { return true }
            panes[index].agentStatus = status
            if let agentIndex = agents.firstIndex(where: { $0.id == id }), agents[agentIndex].status != status {
                // Mirrors herdr 0.9.5: the sequence counts status changes; `completion_seq` is set only while done.
                agents[agentIndex].status = status
                agents[agentIndex].stateChangeSeq += 1
                agents[agentIndex].completionSeq = status == .done ? agents[agentIndex].stateChangeSeq : nil
            }
            return true

        case let .layoutUpdated(layout):
            guard tab(layout.tabID)?.workspaceID == layout.workspaceID else { return false }
            if let index = layouts.firstIndex(where: { $0.tabID == layout.tabID }) {
                layouts[index] = layout
            } else {
                layouts.append(layout)
            }
            return true

        case .paneMoved, .paneExited, .paneAgentDetected, .eventsLost, .unknown:
            return false
        }
    }

    /// Keeps the `Agent` record of `pane` in step with the pane payload; false when an agent appeared, whose record
    /// (sequence numbers, name) only a snapshot carries.
    mutating func syncAgent(of pane: Pane) -> Bool {
        guard let index = agents.firstIndex(where: { $0.id == pane.id }) else { return pane.agent == nil }
        guard pane.agent != nil else {
            agents.remove(at: index)
            return true
        }
        var agent = agents[index]
        if agent.status != pane.agentStatus {
            agent.stateChangeSeq += 1
            agent.completionSeq = pane.agentStatus == .done ? agent.stateChangeSeq : nil
        }
        agent.terminalID = pane.terminalID
        agent.agent = pane.agent
        agent.displayAgent = pane.displayAgent
        agent.title = pane.title
        agent.terminalTitle = pane.terminalTitle
        agent.terminalTitleStripped = pane.terminalTitleStripped
        agent.status = pane.agentStatus
        agent.session = pane.agentSession
        agent.cwd = pane.cwd
        agent.foregroundCWD = pane.foregroundCWD
        agent.revision = pane.revision
        agents[index] = agent
        return true
    }

    mutating func recomputeDerivedState() {
        for index in workspaces.indices {
            let id = workspaces[index].id
            workspaces[index].focused = id == focusedWorkspaceID
            workspaces[index].tabCount = tabs.count { $0.workspaceID == id }
            workspaces[index].paneCount = panes.count { $0.workspaceID == id }
            workspaces[index].agentStatus = .aggregate(panes.lazy.filter { $0.workspaceID == id }.map(\.agentStatus))
        }
        for index in tabs.indices {
            let id = tabs[index].id
            tabs[index].focused = id == focusedTabID
            tabs[index].paneCount = panes.count { $0.tabID == id }
            tabs[index].agentStatus = .aggregate(panes.lazy.filter { $0.tabID == id }.map(\.agentStatus))
        }
        for index in panes.indices { panes[index].focused = panes[index].id == focusedPaneID }
        for index in agents.indices { agents[index].focused = agents[index].id == focusedPaneID }
        for index in layouts.indices {
            let focused = layouts[index].focusedPaneID
            for frame in layouts[index].panes.indices {
                layouts[index].panes[frame].focused = layouts[index].panes[frame].paneID == focused
            }
        }
    }
}

private func upsert<Element: Identifiable>(_ element: Element, in list: inout [Element]) {
    if let index = list.firstIndex(where: { $0.id == element.id }) {
        list[index] = element
    } else {
        list.append(element)
    }
}

extension AgentStatus {
    /// Status Herdr shows for a group of panes: the most urgent one (verified against herdr 0.9.5 snapshots).
    package static func aggregate(_ statuses: some Sequence<AgentStatus>) -> AgentStatus {
        statuses.max { $0.urgency < $1.urgency } ?? .unknown
    }

    private var urgency: Int {
        switch self {
        case .unknown: 0
        case .idle: 1
        case .working: 2
        case .done: 3
        case .blocked: 4
        }
    }
}
