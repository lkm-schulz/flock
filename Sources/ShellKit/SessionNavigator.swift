import Foundation
import HerdrKit

/// Sidebar state of one pane, combining Herdr status, the state the agent reports itself, and pending requests.
///
/// Contract (pure, total):
/// - `waitingOnUser` while a request waits for an answer (`hasPendingRequest`).
/// - `shell` for a pane without a detected agent.
/// - With a `reported` activity, the Herdr status counts only for `done`: `waitingOnUser` and `working` as reported;
///   reported `idle` shows `done` while Herdr reports `done` (finished, not yet seen), else `idle`. Herdr reads the
///   agent screen and errs where the agent knows better (Codex: `idle` while subagents work after the turn, `blocked`
///   during an async question).
/// - Otherwise the Herdr status of the agent, else of the pane:
///   `blocked` as `waitingOnUser`, `connecting` as `working`, the others by name.
public enum PaneActivity: Sendable, Hashable {
    /// The agent shows a dialog or a hook request waits for an answer.
    case waitingOnUser
    case working
    case done
    case idle
    /// A pane without a detected agent.
    case shell
    case unknown
    /// System sleep paused the session, and the user hasn't resumed it. No pane or agent status maps to this case.
    case paused

    /// State of the main agent from the state of the agent itself, in place of the Herdr status.
    public enum Reported: Sendable, Hashable {
        /// A turn or a subagent runs.
        case working
        case idle
        /// The agent or a subagent waits for an approval or a question it cannot go on without.
        case waitingOnUser
    }

    public init(pane: Pane, agent: Agent?, hasPendingRequest: Bool, reported: Reported? = nil) {
        if hasPendingRequest { self = .waitingOnUser; return }
        guard agent != nil || pane.agent != nil else { self = .shell; return }
        let herdr = agent?.status ?? pane.agentStatus
        if let reported {
            self = switch reported {
            case .waitingOnUser: .waitingOnUser
            case .working: .working
            case .idle: herdr == .done ? .done : .idle
            }
            return
        }
        self.init(status: herdr)
    }

    package init(status: AgentStatus) {
        self = switch status {
        case .blocked: .waitingOnUser
        case .connecting, .working: .working
        case .done: .done
        case .idle: .idle
        case .unknown: .unknown
        }
    }
}

/// Display order and keyboard navigation over a `SessionSnapshot`, as the sidebar shows it:
/// workspaces by number, tabs and panes in Herdr display order (`SessionSnapshot.tabs(in:)`, `panes(in:)`).
public struct SessionNavigator: Sendable {
    public let snapshot: SessionSnapshot
    /// Which panes have a chat and how their titles read.
    public let agents: AgentSupport

    private let collapsedWorkspaces: Set<WorkspaceID>

    public init(_ snapshot: SessionSnapshot, agents: AgentSupport, collapsedWorkspaces: Set<WorkspaceID> = []) {
        self.snapshot = snapshot
        self.agents = agents
        self.collapsedWorkspaces = collapsedWorkspaces
    }

    /// A launcher follows the last session in its workspace. A collapsed workspace also anchors the cycle there.
    private func workspaces(from pane: PaneID? = nil, launcher: WorkspaceID? = nil) -> [Workspace] {
        let all = snapshot.orderedWorkspaces
        guard launcher != nil || !collapsedWorkspaces.isEmpty else { return all }
        let current = launcher ?? pane.flatMap { snapshot.pane($0)?.workspaceID }
        if let current, launcher != nil || collapsedWorkspaces.contains(current),
           let index = all.firstIndex(where: { $0.id == current }) {
            let start = index + 1
            return (all[start...] + all[..<start]).filter { !collapsedWorkspaces.contains($0.id) }
        }
        return all.filter { !collapsedWorkspaces.contains($0.id) }
    }

    public var orderedPanes: [Pane] { panes(in: workspaces()) }

    private func panes(in workspaces: [Workspace]) -> [Pane] {
        workspaces.flatMap { workspace in
            snapshot.tabs(in: workspace.id).flatMap { snapshot.panes(in: $0.id) }
        }
    }

    /// Agent panes in sidebar order; Herdr `focus_agent` indexes into this list.
    public var orderedAgentPanes: [Pane] {
        agentPanes(from: nil)
    }

    private func agentPanes(from pane: PaneID?, launcher: WorkspaceID? = nil) -> [Pane] {
        panes(in: workspaces(from: pane, launcher: launcher)).filter { snapshot.agent(in: $0.id) != nil }
    }

    /// Row title of a pane: pane label, agent title, terminal title, working directory name, pane ID. Titles from the
    /// terminal read as `AgentSupport.displayTitle` gives them for the agent of the pane.
    public static func title(of pane: Pane, agent: Agent?, agents: AgentSupport) -> String {
        let kind = agent?.agent ?? pane.agent
        let terminal = [agent.map(\.displayTitle), pane.terminalTitleStripped, pane.title]
            .map { $0.map { agents.displayTitle($0, kind: kind).trimmingCharacters(in: .whitespaces) } }
        let candidates = [pane.label] + terminal + [(pane.foregroundCWD ?? pane.cwd).map { ($0 as NSString).lastPathComponent }]
        return candidates.compactMap { $0 }.first { !$0.isEmpty && $0 != pane.id.rawValue } ?? pane.id.rawValue
    }

    /// Row title of `pane` with its agent from the snapshot.
    public func title(of pane: Pane) -> String { Self.title(of: pane, agent: snapshot.agent(in: pane.id), agents: agents) }

    /// Whether the pane runs an agent with a chat view.
    public func hasChat(_ pane: PaneID) -> Bool {
        agents.hasChat(kind: snapshot.agent(in: pane)?.agent ?? snapshot.pane(pane)?.agent)
    }

    /// Pane to show when a tab is chosen: the most recent of `recent` still in the tab, else the pane Herdr focuses
    /// in it, else its first pane. Entries of `recent` for closed panes or panes moved elsewhere never match.
    public func representativePane(of tab: TabID, recent: [PaneID] = []) -> PaneID? {
        let panes = snapshot.panes(in: tab)
        if let seen = recent.first(where: { id in panes.contains { $0.id == id } }) { return seen }
        if let focused = snapshot.layout(of: tab)?.focusedPaneID, panes.contains(where: { $0.id == focused }) {
            return focused
        }
        return panes.first?.id
    }

    /// Pane to show when a workspace is chosen: the most recent of `recent` still in the workspace, else the
    /// representative pane of the tab Herdr has active in it, else of its first tab.
    public func representativePane(of workspace: WorkspaceID, recent: [PaneID] = []) -> PaneID? {
        if let seen = recent.first(where: { snapshot.pane($0)?.workspaceID == workspace }) { return seen }
        let tabs = snapshot.tabs(in: workspace)
        let active = snapshot.workspace(workspace)?.activeTabID
        let tab = tabs.first { $0.id == active } ?? tabs.first
        return tab.flatMap { representativePane(of: $0.id) }
    }

    private func selectableWorkspaces(from pane: PaneID? = nil) -> [Workspace] {
        let populated = Set(snapshot.panes.map(\.workspaceID))
        return workspaces(from: pane).filter { populated.contains($0.id) }
    }

    /// Workspace `offset` positions from the one holding `pane`, wrapping; first workspace when `pane` is nil.
    public func workspace(offset: Int, from pane: PaneID?) -> WorkspaceID? {
        let workspaces = selectableWorkspaces(from: pane).map(\.id)
        let current = pane.flatMap { snapshot.pane($0)?.workspaceID }
        return Self.step(workspaces, from: current, by: offset)
    }

    /// Tab navigation stays within a visible workspace. A collapsed workspace yields to the next visible workspace in the direction of travel.
    private func tabWorkspace(from pane: Pane?, offset: Int) -> WorkspaceID? {
        if let pane, !collapsedWorkspaces.contains(pane.workspaceID) { return pane.workspaceID }
        return workspace(offset: offset, from: pane?.id)
    }

    public func tab(offset: Int, from pane: PaneID?) -> TabID? {
        guard let pane = pane.flatMap(snapshot.pane), let workspace = tabWorkspace(from: pane, offset: offset) else { return nil }
        return Self.step(snapshot.tabs(in: workspace).map(\.id), from: pane.tabID, by: offset)
    }

    package func cycle(
        _ target: ShellCommand.SessionScope, offset: Int, from pane: PaneID?, launcher: WorkspaceID? = nil
    ) -> PaneID? {
        let visible = workspaces(from: pane, launcher: launcher)
        let workspace = launcher ?? pane.flatMap { snapshot.pane($0)?.workspaceID }
        let rows = panes(in: target.inWorkspace ? visible.filter { $0.id == workspace } : visible)
        guard !rows.isEmpty else { return nil }
        // Keep the terminal as the starting position even when only agents are eligible.
        let start = rows.firstIndex { $0.id == pane } ?? (offset > 0 ? -1 : 0)
        for distance in 1...rows.count {
            let row = rows[(start + distance * offset.signum() + rows.count) % rows.count]
            if !target.agentsOnly || snapshot.agent(in: row.id) != nil {
                return row.id
            }
        }
        return nil
    }

    /// Agent pane `offset` positions from `pane` in sidebar order, wrapping.
    public func agentPane(
        offset: Int, from pane: PaneID?, launcher: WorkspaceID? = nil,
        matching predicate: (Pane) -> Bool = { _ in true }
    ) -> PaneID? {
        let candidates = agentPanes(from: pane, launcher: launcher)
        return Self.step(candidates.filter(predicate).map(\.id), from: pane, by: offset)
    }

    /// 1-based `index` into the workspaces, as Herdr `switch_workspace`.
    public func workspace(at index: Int) -> WorkspaceID? {
        selectableWorkspaces()[safe: index - 1]?.id
    }

    /// 1-based `index` into the tabs of the workspace holding `pane`, as Herdr `switch_tab`.
    public func tab(at index: Int, from pane: PaneID?) -> TabID? {
        guard let workspace = tabWorkspace(from: pane.flatMap(snapshot.pane), offset: 1) else { return nil }
        return snapshot.tabs(in: workspace).map(\.id)[safe: index - 1]
    }

    /// 1-based `index` into the agent panes, as Herdr `focus_agent`.
    public func agentPane(at index: Int) -> PaneID? {
        orderedAgentPanes.map(\.id)[safe: index - 1]
    }

    package func numberedPanes(_ scope: ShellCommand.SessionScope, workspace: WorkspaceID?) -> [PaneID] {
        let visible = workspaces()
        let rows = panes(in: scope.inWorkspace ? visible.filter { $0.id == workspace } : visible)
        return rows.compactMap { row in
            scope.agentsOnly && snapshot.agent(in: row.id) == nil ? nil : row.id
        }
    }

    /// First pane after `pane` in sidebar order that `excluded` does not contain, preferring panes with a chat; wraps.
    /// Used to fill a new split with something not yet on screen.
    public func nextPane(after pane: PaneID?, excluding excluded: Set<PaneID>) -> PaneID? {
        let all = orderedPanes.map(\.id)
        let start = pane.flatMap { all.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        let rotated = Array(all[start...] + all[..<start]).filter { !excluded.contains($0) }
        return rotated.first(where: hasChat) ?? rotated.first
    }

    /// Whether `pane` matches a sidebar search: case-insensitive substring of any label, title, agent, cwd or ID of
    /// the pane, its tab or its workspace. Empty queries match everything.
    public func matches(_ pane: Pane, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let agent = snapshot.agent(in: pane.id)
        let fields: [String?] = [
            pane.id.rawValue, pane.label, pane.title, pane.terminalTitleStripped, pane.agent, pane.cwd,
            pane.foregroundCWD, agent?.displayTitle, agent?.name,
            snapshot.tab(pane.tabID)?.label, snapshot.workspace(pane.workspaceID)?.label,
        ]
        return fields.contains { $0?.localizedStandardContains(query) ?? false }
    }

    /// Element `offset` positions from `current` in `ids`, wrapping; first (or last, for negative offsets) element when
    /// `current` is absent.
    public static func step<ID: Equatable>(_ ids: [ID], from current: ID?, by offset: Int) -> ID? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return offset >= 0 ? ids.first : ids.last }
        return ids[((index + offset) % ids.count + ids.count) % ids.count]
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
