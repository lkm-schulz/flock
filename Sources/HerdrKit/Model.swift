import Foundation

// Domain model of one Herdr server session, mirroring `session.snapshot` (API protocol 22, schema_version 1).
// Field names follow the wire schema (`herdr api schema --json`); optional wire fields are optional here.
// IDs are opaque strings, stable for the lifetime of the entity and never reused after close.

/// Common shape of Herdr identifiers: a string wrapper that encodes as a bare JSON string.
public protocol HerdrIdentifier: RawRepresentable, Hashable, Sendable, Codable, Comparable,
    ExpressibleByStringLiteral, CustomStringConvertible where RawValue == String
{
    init(rawValue: String)
}

public extension HerdrIdentifier {
    init(stringLiteral value: String) { self.init(rawValue: value) }
    var description: String { rawValue }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Workspace ID, e.g. `w1`.
public struct WorkspaceID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Tab ID, e.g. `w1:t4`.
public struct TabID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Pane ID, e.g. `w1:p2`. Moving a pane to another workspace issues a new pane ID.
public struct PaneID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Stable handle of the PTY behind a pane, e.g. `term_660617b300c202a`; survives pane moves.
public struct TerminalID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Agent state as classified by Herdr. Workspace and tab values aggregate their children.
/// Unknown wire values decode as `.unknown`.
public enum AgentStatus: String, Sendable, Hashable, Codable, CaseIterable {
    case idle, connecting, working, blocked, done, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentStatus(rawValue: raw) ?? .unknown
    }
}

/// Direction of a pane split: `right` places the new pane beside, `down` below.
public enum SplitDirection: String, Sendable, Hashable, Codable {
    case right, down
}

/// Git worktree a workspace was opened for.
public struct WorkspaceWorktree: Sendable, Hashable, Codable {
    public var repoKey: String
    public var repoName: String
    public var repoRoot: String
    public var checkoutPath: String
    public var isLinkedWorktree: Bool

    public init(repoKey: String, repoName: String, repoRoot: String, checkoutPath: String, isLinkedWorktree: Bool) {
        self.repoKey = repoKey
        self.repoName = repoName
        self.repoRoot = repoRoot
        self.checkoutPath = checkoutPath
        self.isLinkedWorktree = isLinkedWorktree
    }

    enum CodingKeys: String, CodingKey {
        case repoKey = "repo_key", repoName = "repo_name", repoRoot = "repo_root"
        case checkoutPath = "checkout_path", isLinkedWorktree = "is_linked_worktree"
    }
}

/// A workspace ("space" in the UI).
public struct Workspace: Identifiable, Sendable, Hashable, Codable {
    public var id: WorkspaceID
    /// Display order, not an index.
    public var number: Int
    public var label: String
    public var focused: Bool
    public var paneCount: Int
    public var tabCount: Int
    public var activeTabID: TabID
    public var agentStatus: AgentStatus
    public var worktree: WorkspaceWorktree?

    public init(
        id: WorkspaceID, number: Int, label: String, focused: Bool = false, paneCount: Int = 0, tabCount: Int = 0,
        activeTabID: TabID, agentStatus: AgentStatus = .unknown, worktree: WorkspaceWorktree? = nil
    ) {
        self.id = id
        self.number = number
        self.label = label
        self.focused = focused
        self.paneCount = paneCount
        self.tabCount = tabCount
        self.activeTabID = activeTabID
        self.agentStatus = agentStatus
        self.worktree = worktree
    }

    enum CodingKeys: String, CodingKey {
        case id = "workspace_id", number, label, focused, paneCount = "pane_count", tabCount = "tab_count"
        case activeTabID = "active_tab_id", agentStatus = "agent_status", worktree
    }
}

/// A tab inside a workspace.
public struct Tab: Identifiable, Sendable, Hashable, Codable {
    public var id: TabID
    public var workspaceID: WorkspaceID
    /// Display order, not an index; numbers keep counting across closed tabs.
    public var number: Int
    public var label: String
    public var focused: Bool
    public var paneCount: Int
    public var agentStatus: AgentStatus

    public init(
        id: TabID, workspaceID: WorkspaceID, number: Int, label: String, focused: Bool = false, paneCount: Int = 0,
        agentStatus: AgentStatus = .unknown
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.number = number
        self.label = label
        self.focused = focused
        self.paneCount = paneCount
        self.agentStatus = agentStatus
    }

    enum CodingKeys: String, CodingKey {
        case id = "tab_id", workspaceID = "workspace_id", number, label, focused, paneCount = "pane_count"
        case agentStatus = "agent_status"
    }
}

/// Session reported by an agent integration. `agent` is the Herdr agent kind (`claude`, `codex`); for Claude Code,
/// `kind == "id"` and `value` is the Claude session UUID.
public struct AgentSessionRef: Sendable, Hashable, Codable {
    public var source: String
    public var agent: String
    /// `id` or `path`.
    public var kind: String
    public var value: String

    public init(source: String, agent: String, kind: String, value: String) {
        self.source = source
        self.agent = agent
        self.kind = kind
        self.value = value
    }

    /// Session id of the agent, when this reference names one by id rather than by path.
    public var sessionID: String? {
        kind == "id" ? value : nil
    }
}

/// Scroll position of a pane, in terminal rows.
public struct PaneScroll: Sendable, Hashable, Codable {
    public var offsetFromBottom: Int
    public var maxOffsetFromBottom: Int
    public var viewportRows: Int

    public init(offsetFromBottom: Int, maxOffsetFromBottom: Int, viewportRows: Int) {
        self.offsetFromBottom = offsetFromBottom
        self.maxOffsetFromBottom = maxOffsetFromBottom
        self.viewportRows = viewportRows
    }

    enum CodingKeys: String, CodingKey {
        case offsetFromBottom = "offset_from_bottom", maxOffsetFromBottom = "max_offset_from_bottom"
        case viewportRows = "viewport_rows"
    }
}

/// A terminal pane. Agent panes carry `agent` and usually `agentSession`.
public struct Pane: Identifiable, Sendable, Hashable, Codable {
    public var id: PaneID
    public var terminalID: TerminalID
    public var workspaceID: WorkspaceID
    public var tabID: TabID
    public var focused: Bool
    public var label: String?
    public var title: String?
    public var cwd: String?
    public var foregroundCWD: String?
    /// Raw terminal title, may carry a status glyph prefix.
    public var terminalTitle: String?
    public var terminalTitleStripped: String?
    public var agent: String?
    public var displayAgent: String?
    public var agentStatus: AgentStatus
    public var agentSession: AgentSessionRef?
    public var scroll: PaneScroll?
    /// Increments on every pane change; usable as a cache key.
    public var revision: Int

    public init(
        id: PaneID, terminalID: TerminalID, workspaceID: WorkspaceID, tabID: TabID, focused: Bool = false,
        label: String? = nil, title: String? = nil, cwd: String? = nil, foregroundCWD: String? = nil,
        terminalTitle: String? = nil, terminalTitleStripped: String? = nil, agent: String? = nil,
        displayAgent: String? = nil, agentStatus: AgentStatus = .unknown, agentSession: AgentSessionRef? = nil,
        scroll: PaneScroll? = nil, revision: Int = 0
    ) {
        self.id = id
        self.terminalID = terminalID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.focused = focused
        self.label = label
        self.title = title
        self.cwd = cwd
        self.foregroundCWD = foregroundCWD
        self.terminalTitle = terminalTitle
        self.terminalTitleStripped = terminalTitleStripped
        self.agent = agent
        self.displayAgent = displayAgent
        self.agentStatus = agentStatus
        self.agentSession = agentSession
        self.scroll = scroll
        self.revision = revision
    }

    enum CodingKeys: String, CodingKey {
        case id = "pane_id", terminalID = "terminal_id", workspaceID = "workspace_id", tabID = "tab_id", focused
        case label, title, cwd, foregroundCWD = "foreground_cwd", terminalTitle = "terminal_title"
        case terminalTitleStripped = "terminal_title_stripped", agent, displayAgent = "display_agent"
        case agentStatus = "agent_status", agentSession = "agent_session", scroll, revision
    }
}

/// An agent detected in a pane. Keyed by pane: `id` is the pane ID.
public struct Agent: Identifiable, Sendable, Hashable, Codable {
    public var id: PaneID
    public var terminalID: TerminalID
    public var workspaceID: WorkspaceID
    public var tabID: TabID
    /// Agent kind, e.g. `claude`, `codex`.
    public var agent: String?
    public var displayAgent: String?
    /// Name given with `agent rename`; agent-level commands accept it as target.
    public var name: String?
    public var title: String?
    public var terminalTitle: String?
    public var terminalTitleStripped: String?
    public var status: AgentStatus
    /// False only when the session is known to have no prompt history.
    public var hasSent: Bool?
    public var session: AgentSessionRef?
    public var focused: Bool
    public var cwd: String?
    public var foregroundCWD: String?
    /// Increases monotonically on every state change of this agent.
    public var stateChangeSeq: Int
    /// Sequence of the last completed idle transition.
    public var completionSeq: Int?
    public var revision: Int

    public init(
        id: PaneID, terminalID: TerminalID, workspaceID: WorkspaceID, tabID: TabID, agent: String? = nil,
        displayAgent: String? = nil, name: String? = nil, title: String? = nil, terminalTitle: String? = nil,
        terminalTitleStripped: String? = nil, status: AgentStatus = .unknown, session: AgentSessionRef? = nil,
        focused: Bool = false, cwd: String? = nil, foregroundCWD: String? = nil, stateChangeSeq: Int = 0,
        completionSeq: Int? = nil, revision: Int = 0, hasSent: Bool? = nil
    ) {
        self.id = id
        self.terminalID = terminalID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.agent = agent
        self.displayAgent = displayAgent
        self.name = name
        self.title = title
        self.terminalTitle = terminalTitle
        self.terminalTitleStripped = terminalTitleStripped
        self.status = status
        self.session = session
        self.focused = focused
        self.cwd = cwd
        self.foregroundCWD = foregroundCWD
        self.stateChangeSeq = stateChangeSeq
        self.hasSent = hasSent
        self.completionSeq = completionSeq
        self.revision = revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(PaneID.self, forKey: .id)
        terminalID = try c.decode(TerminalID.self, forKey: .terminalID)
        workspaceID = try c.decode(WorkspaceID.self, forKey: .workspaceID)
        tabID = try c.decode(TabID.self, forKey: .tabID)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        displayAgent = try c.decodeIfPresent(String.self, forKey: .displayAgent)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        terminalTitle = try c.decodeIfPresent(String.self, forKey: .terminalTitle)
        terminalTitleStripped = try c.decodeIfPresent(String.self, forKey: .terminalTitleStripped)
        status = try c.decode(AgentStatus.self, forKey: .status)
        hasSent = try c.decodeIfPresent(Bool.self, forKey: .hasSent)
        session = try c.decodeIfPresent(AgentSessionRef.self, forKey: .session)
        focused = try c.decode(Bool.self, forKey: .focused)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        foregroundCWD = try c.decodeIfPresent(String.self, forKey: .foregroundCWD)
        stateChangeSeq = try c.decodeIfPresent(Int.self, forKey: .stateChangeSeq) ?? 0
        completionSeq = try c.decodeIfPresent(Int.self, forKey: .completionSeq)
        revision = try c.decode(Int.self, forKey: .revision)
    }

    enum CodingKeys: String, CodingKey {
        case id = "pane_id", terminalID = "terminal_id", workspaceID = "workspace_id", tabID = "tab_id", agent
        case displayAgent = "display_agent", name, title, terminalTitle = "terminal_title"
        case terminalTitleStripped = "terminal_title_stripped", status = "agent_status", session = "agent_session"
        case focused, cwd, foregroundCWD = "foreground_cwd", stateChangeSeq = "state_change_seq"
        case completionSeq = "completion_seq", revision, hasSent = "has_sent"
    }

    /// Best human-readable title: stripped terminal title, then name, then pane ID.
    public var displayTitle: String {
        [terminalTitleStripped, title, name].compactMap { $0 }.first { !$0.isEmpty } ?? id.rawValue
    }
}

/// Rectangle in terminal cells.
public struct LayoutRect: Sendable, Hashable, Codable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Geometry of one tab: pane rectangles and split dividers, in terminal cells.
public struct TabLayout: Sendable, Hashable, Codable {
    public struct PaneFrame: Sendable, Hashable, Codable {
        public var paneID: PaneID
        public var focused: Bool
        public var rect: LayoutRect

        public init(paneID: PaneID, focused: Bool, rect: LayoutRect) {
            self.paneID = paneID
            self.focused = focused
            self.rect = rect
        }

        enum CodingKeys: String, CodingKey { case paneID = "pane_id", focused, rect }
    }

    public struct Split: Sendable, Hashable, Codable {
        public var id: String
        public var direction: SplitDirection
        public var ratio: Double
        public var rect: LayoutRect

        public init(id: String, direction: SplitDirection, ratio: Double, rect: LayoutRect) {
            self.id = id
            self.direction = direction
            self.ratio = ratio
            self.rect = rect
        }
    }

    public var workspaceID: WorkspaceID
    public var tabID: TabID
    public var zoomed: Bool
    public var area: LayoutRect
    public var focusedPaneID: PaneID
    public var panes: [PaneFrame]
    public var splits: [Split]

    public init(
        workspaceID: WorkspaceID, tabID: TabID, zoomed: Bool = false, area: LayoutRect, focusedPaneID: PaneID,
        panes: [PaneFrame], splits: [Split] = []
    ) {
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.zoomed = zoomed
        self.area = area
        self.focusedPaneID = focusedPaneID
        self.panes = panes
        self.splits = splits
    }

    enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id", tabID = "tab_id", zoomed, area, focusedPaneID = "focused_pane_id"
        case panes, splits
    }
}

/// Complete state of one Herdr server, as returned by `session.snapshot` (`result.snapshot`).
/// Arrays keep server order; sort by `number` for display order.
public struct SessionSnapshot: Sendable, Hashable, Codable {
    public var version: String
    public var protocolVersion: Int
    public var focusedWorkspaceID: WorkspaceID?
    public var focusedTabID: TabID?
    public var focusedPaneID: PaneID?
    public var workspaces: [Workspace]
    public var tabs: [Tab]
    public var panes: [Pane]
    public var layouts: [TabLayout]
    public var agents: [Agent]

    public init(
        version: String = "", protocolVersion: Int = 0, focusedWorkspaceID: WorkspaceID? = nil,
        focusedTabID: TabID? = nil, focusedPaneID: PaneID? = nil, workspaces: [Workspace] = [], tabs: [Tab] = [],
        panes: [Pane] = [], layouts: [TabLayout] = [], agents: [Agent] = []
    ) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.focusedWorkspaceID = focusedWorkspaceID
        self.focusedTabID = focusedTabID
        self.focusedPaneID = focusedPaneID
        self.workspaces = workspaces
        self.tabs = tabs
        self.panes = panes
        self.layouts = layouts
        self.agents = agents
    }

    public static let empty = SessionSnapshot()

    enum CodingKeys: String, CodingKey {
        case version, protocolVersion = "protocol", focusedWorkspaceID = "focused_workspace_id"
        case focusedTabID = "focused_tab_id", focusedPaneID = "focused_pane_id", workspaces, tabs, panes, layouts
        case agents
    }

    public func workspace(_ id: WorkspaceID) -> Workspace? { workspaces.first { $0.id == id } }
    public func tab(_ id: TabID) -> Tab? { tabs.first { $0.id == id } }
    public func pane(_ id: PaneID) -> Pane? { panes.first { $0.id == id } }
    public func agent(in pane: PaneID) -> Agent? { agents.first { $0.id == pane } }
    public func layout(of tab: TabID) -> TabLayout? { layouts.first { $0.tabID == tab } }

    /// Tabs of a workspace in display order: list order. `Tab.number` keeps the creation order after `tab.move`.
    public func tabs(in workspace: WorkspaceID) -> [Tab] { tabs.filter { $0.workspaceID == workspace } }

    /// Panes of a tab in layout order (split tree in order, as `pane.swap` leaves it); panes missing from the layout
    /// follow in list order. `pane.swap` updates only the layout, not the pane list.
    public func panes(in tab: TabID) -> [Pane] {
        let panes = panes.filter { $0.tabID == tab }
        guard let frames = layout(of: tab)?.panes, frames.count > 1 else { return panes }
        let rank = Dictionary(frames.enumerated().map { ($1.paneID, $0) }, uniquingKeysWith: { first, _ in first })
        return panes.enumerated()
            .sorted { (rank[$0.element.id] ?? frames.count + $0.offset) < (rank[$1.element.id] ?? frames.count + $1.offset) }
            .map(\.element)
    }

    /// Workspaces in display order.
    public var orderedWorkspaces: [Workspace] { workspaces.sorted { $0.number < $1.number } }
}

/// Reply to `ping`.
public struct ServerInfo: Sendable, Hashable, Codable {
    public var version: String
    public var protocolVersion: Int

    public init(version: String, protocolVersion: Int) {
        self.version = version
        self.protocolVersion = protocolVersion
    }

    enum CodingKeys: String, CodingKey { case version, protocolVersion = "protocol" }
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
        case .connecting, .working: 2
        case .done: 3
        case .blocked: 4
        }
    }
}
