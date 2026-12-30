/// One command row of the command bar.
public struct PaletteCommand: Sendable, Hashable, Identifiable {
    /// Stable across launches; the recent commands are stored by ID.
    public let id: String
    public let title: String
    /// Area of the command (`Sessions`, the agent name); search matches the group too.
    public let group: String
    /// Key equivalent shown on the row.
    public let keys: String?
    /// Words that find the command without showing on the row.
    public let keywords: String
    /// Why the command cannot run now, as a state shown to the user; nil while the command can run.
    public let unavailable: String?

    public init(id: String, title: String, group: String, keys: String? = nil, keywords: String = "", unavailable: String? = nil) {
        self.keywords = keywords
        self.unavailable = unavailable
        self.id = id
        self.title = title
        self.group = group
        self.keys = keys
    }

    /// Rank for `query`: `CommandBar.rank` of the title, else 3 when every word of the query occurs in the group or
    /// title, else 4 when every word starts a word of the group, title or keywords; nil without a match.
    func rank(query: String) -> Int? {
        if let rank = CommandBar.rank(title, query: query) { return rank }
        let text = "\(group) \(title)"
        let words = query.split(separator: " ")
        if words.allSatisfy({ CommandBar.rank(text, query: String($0)) != nil }) { return 3 }
        let all = "\(text) \(keywords)"
        return words.allSatisfy { (CommandBar.rank(all, query: String($0)) ?? 2) < 2 } ? 4 : nil
    }
}

/// A shell command the command palette offers.
public struct ShellPaletteCommand: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let group: String
    public let command: ShellCommand

    /// Shell commands of the palette. Numbered targets are left out, since ⌘P reaches them by name; so are the palette
    /// itself and Copy as Plain Text, whose selection ends when the palette takes the keyboard.
    public static func all(nativeSessions: Bool) -> [ShellPaletteCommand] {
        (nativeSessions ? FlockWindowShortcuts.paletteCommands : herdr).filter {
            switch $0.command {
            case .commandPalette, .copyPlainText, .selectWorkspaceIndex, .selectSessionIndex, .selectTabIndex,
                 .selectAgentIndex:
                false
            default: true
            }
        }
    }

    private static let herdr: [ShellPaletteCommand] = [
        .init(id: "new_split", title: "New Split", group: "Windows", command: .newSplit),
        .init(id: "close_split", title: "Close Split", group: "Windows", command: .closeSplit),
        .init(id: "next_split", title: "Next Split", group: "Windows", command: .focusSplit(offset: 1)),
        .init(id: "previous_split", title: "Previous Split", group: "Windows", command: .focusSplit(offset: -1)),
        .init(id: "zoom", title: "Zoom Split", group: "Windows", command: .toggleZoom),
        .init(id: "toggle_sidebar", title: "Toggle Sidebar", group: "Windows", command: .toggleSidebar),
        .init(id: "increase_font_size", title: "Increase Font Size", group: "Windows", command: .resizeFonts(by: 1)),
        .init(id: "decrease_font_size", title: "Decrease Font Size", group: "Windows", command: .resizeFonts(by: -1)),
        .init(id: "reset_font_size", title: "Reset Font Size", group: "Windows", command: .resetFontSizes),
        .init(id: "toggle_chat_terminal", title: "Toggle Chat and Terminal", group: "Windows", command: .toggleChatTerminal),
        .init(id: "settings", title: "Settings", group: "Windows", command: .openSettings),
        .init(id: "switch_pane", title: "Switch to Pane", group: "Panes", command: .quickSwitch),
        .init(id: "split_right", title: "Split Herdr Pane Right", group: "Panes", command: .herdrSplit(.right)),
        .init(id: "split_down", title: "Split Herdr Pane Down", group: "Panes", command: .herdrSplit(.down)),
        .init(id: "rename_pane", title: "Rename Pane", group: "Panes", command: .renamePane),
        .init(id: "close_pane", title: "Close Pane", group: "Panes", command: .closePane),
        .init(id: "open_in_terminal", title: "Open in Terminal", group: "Panes", command: .openInTerminal),
        .init(id: "focus_in_herdr", title: "Focus in Herdr", group: "Panes", command: .focusInHerdr),
        .init(id: "waiting_agent", title: "Next Waiting Agent", group: "Agents", command: .selectWaitingAgent),
        .init(id: "next_agent", title: "Next Agent", group: "Agents", command: .selectAgent(offset: 1)),
        .init(id: "previous_agent", title: "Previous Agent", group: "Agents", command: .selectAgent(offset: -1)),
        .init(id: "new_tab", title: "New Tab", group: "Tabs", command: .newTab),
        .init(id: "rename_tab", title: "Rename Tab", group: "Tabs", command: .renameTab),
        .init(id: "close_tab", title: "Close Tab", group: "Tabs", command: .closeTab),
        .init(id: "next_tab", title: "Next Tab", group: "Tabs", command: .selectTab(offset: 1)),
        .init(id: "previous_tab", title: "Previous Tab", group: "Tabs", command: .selectTab(offset: -1)),
        .init(id: "move_tab_up", title: "Move Tab Up", group: "Tabs", command: .moveTab(offset: -1)),
        .init(id: "move_tab_down", title: "Move Tab Down", group: "Tabs", command: .moveTab(offset: 1)),
        .init(id: "new_workspace", title: "New Workspace", group: "Workspaces", command: .newWorkspace),
        .init(id: "rename_workspace", title: "Rename Workspace", group: "Workspaces", command: .renameWorkspace),
        .init(id: "close_workspace", title: "Close Workspace", group: "Workspaces", command: .closeWorkspace),
        .init(id: "toggle_workspace_collapse", title: "Collapse or Expand Workspace", group: "Workspaces", command: .toggleWorkspaceCollapse),
        .init(id: "toggle_all_workspaces_collapse", title: "Collapse or Expand All Workspaces", group: "Workspaces", command: .toggleAllWorkspacesCollapse),
        .init(id: "next_workspace", title: "Next Workspace", group: "Workspaces", command: .selectWorkspace(offset: 1)),
        .init(id: "previous_workspace", title: "Previous Workspace", group: "Workspaces", command: .selectWorkspace(offset: -1)),
        .init(id: "move_workspace_up", title: "Move Workspace Up", group: "Workspaces", command: .moveWorkspace(offset: -1)),
        .init(id: "move_workspace_down", title: "Move Workspace Down", group: "Workspaces", command: .moveWorkspace(offset: 1)),
    ]
}

/// IDs of the commands last run from the palette, most recent first.
public enum RecentCommands {
    public static let limit = 5

    public static func adding(_ id: String, to recent: [String]) -> [String] {
        Array(([id] + recent.filter { $0 != id }).prefix(limit))
    }
}
