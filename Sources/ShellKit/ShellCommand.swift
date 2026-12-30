import Foundation
import HerdrKit
import KeymapKit

/// An action of the app shell, triggered from the menu bar, a Herdr key binding or a context menu.
public enum ShellCommand: Sendable, Hashable {
    // Window splits (app only; Herdr panes are unaffected).
    case newSplit
    case closeSplit, closeWindow
    case focusSplit(offset: Int)
    case toggleZoom
    case toggleChatTerminal
    // Herdr mutations on the pane of the focused split.
    case herdrSplit(SplitDirection)
    case newTab, renameTab, closeTab
    case newWorkspace, renameWorkspace, closeWorkspace
    case renamePane, closePane
    /// Moves the workspace or tab of the focused split's pane by `offset` places in the sidebar (negative = up).
    case moveWorkspace(offset: Int)
    case moveTab(offset: Int)
    // Navigation: shows the target pane in the focused split.
    case selectWorkspace(offset: Int)
    case selectWorkspaceIndex(Int)
    case selectTab(offset: Int)
    case selectTabIndex(Int)
    case selectAgent(offset: Int)
    public enum SessionScope: Sendable, Hashable {
        case sessions, workspaceSessions, agents, workspaceAgents

        package var agentsOnly: Bool { self == .agents || self == .workspaceAgents }
        package var inWorkspace: Bool { self == .workspaceSessions || self == .workspaceAgents }
    }
    case cycleSession(SessionScope, offset: Int)
    case selectAgentIndex(Int)
    case selectSessionIndex(SessionScope, Int)
    case selectWaitingAgent
    // Window and app.
    case toggleSidebar
    /// Collapses or expands the sidebar section of the focused workspace.
    case toggleWorkspaceCollapse
    /// Collapses every workspace section, or expands all of them once every section is collapsed.
    case toggleAllWorkspacesCollapse
    /// Opens the command bar on the focused split (pane picker and quick switcher).
    case quickSwitch
    /// Opens the command bar on the focused split as a list of commands.
    case commandPalette
    case findInChat, findNext, findPrevious, searchMessages
    case cycleRecentSession(offset: Int)
    /// Changes the chat and code font size by `points`.
    case resizeFonts(by: Int)
    case resetFontSizes
    case openSettings
    case copyPlainText
    case reopenSession, generateSessionTitle, copySessionID
    case openInTerminal
    case focusInHerdr

    /// The shell command a Herdr key binding runs in the app; nil for actions without an app equivalent
    /// (they stay available in the Herdr TUI). Herdr panes map to app splits for focus and zoom, because a split is
    /// what the app shows where the TUI shows a pane.
    public init?(_ action: HerdrAction) {
        switch action {
        case .settings: self = .openSettings
        case .openNotificationTarget: self = .selectWaitingAgent
        case .workspacePicker, .goto: self = .quickSwitch
        case .newWorkspace: self = .newWorkspace
        case .renameWorkspace: self = .renameWorkspace
        case .closeWorkspace: self = .closeWorkspace
        case .previousWorkspace: self = .selectWorkspace(offset: -1)
        case .nextWorkspace: self = .selectWorkspace(offset: 1)
        case let .switchWorkspace(index): self = .selectWorkspaceIndex(index)
        case .previousAgent: self = .selectAgent(offset: -1)
        case .nextAgent: self = .selectAgent(offset: 1)
        case let .focusAgent(index): self = .selectAgentIndex(index)
        case .newTab: self = .newTab
        case .renameTab: self = .renameTab
        case .previousTab: self = .selectTab(offset: -1)
        case .nextTab: self = .selectTab(offset: 1)
        case let .switchTab(index): self = .selectTabIndex(index)
        case .closeTab: self = .closeTab
        case .moveTabPrevious: self = .moveTab(offset: -1)
        case .moveTabNext: self = .moveTab(offset: 1)
        case .renamePane: self = .renamePane
        case .focusPaneLeft, .focusPaneUp, .cyclePanePrevious: self = .focusSplit(offset: -1)
        case .focusPaneRight, .focusPaneDown, .cyclePaneNext: self = .focusSplit(offset: 1)
        case .splitVertical: self = .herdrSplit(.right)
        case .splitHorizontal: self = .herdrSplit(.down)
        case .closePane: self = .closePane
        case .zoom: self = .toggleZoom
        case .toggleSidebar: self = .toggleSidebar
        case .help, .detach, .reloadConfig, .newWorktree, .openWorktree, .removeWorktree, .remoteImagePaste,
             .editScrollback, .clearPane, .lastPane, .resizeMode, .resizePaneLeft,
             .resizePaneDown, .resizePaneUp, .resizePaneRight, .navigateWorkspaceUp, .navigateWorkspaceDown,
             .navigatePaneLeft, .navigatePaneDown, .navigatePaneUp, .navigatePaneRight:
            return nil
        }
    }
}

public extension ShellCommand {
    /// The shell command a shortcut runs; nil for `[[keys.command]]` entries and actions without an app equivalent.
    init?(_ target: ShortcutTarget) {
        guard case let .action(action) = target else { return nil }
        self.init(action)
    }
}
