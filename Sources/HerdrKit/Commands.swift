import Foundation

/// Logical key name understood by `pane.send_keys` and `agent.send_keys`, e.g. `enter`, `esc`, `shift+tab`, `ctrl+c`.
/// Herdr validates all keys of one call before writing any byte.
public struct PaneKey: RawRepresentable, Sendable, Hashable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let enter: PaneKey = "enter"
    public static let escape: PaneKey = "esc"
    public static let tab: PaneKey = "tab"
    public static let shiftTab: PaneKey = "shift+tab"
    public static let ctrlC: PaneKey = "ctrl+c"
    public static let ctrlV: PaneKey = "ctrl+v"
}

public protocol PaneKeyInput: Sendable {
    /// Sends logical keys (`pane.send_keys`).
    func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws
}

/// Input into one pane. The only Herdr surface ClaudeKit depends on.
///
/// Contract:
/// - Thread safety: `Sendable`; calls may come from any task. Calls to the same pane are applied in call order when
///   each call is awaited before the next is made; concurrent calls have no ordering guarantee.
/// - Every method returns after Herdr accepted the input, not after the program in the pane processed it.
/// - Errors: `HerdrError`. `prompt` throws `.server(code: "agent_blocked", …)` while the agent shows a dialog.
public protocol PaneInput: PaneKeyInput {
    /// Submits text to the agent in the pane, bracketed-paste aware, followed by Enter (`agent.prompt`).
    func prompt(_ text: String, to pane: PaneID) async throws
    /// Writes literal text without Enter (`pane.send_text`).
    func sendText(_ text: String, to pane: PaneID) async throws
}

public extension PaneInput {
    /// Sends text as one bracketed paste, as a terminal does for drag and drop. Claude Code turns a pasted image path
    /// into an image attachment; typed text stays a plain path.
    func paste(_ text: String, to pane: PaneID) async throws {
        try await sendText("\u{1b}[200~\(text)\u{1b}[201~", to: pane)
    }
}

/// Reads what a pane shows.
///
/// Contract:
/// - Thread safety: `Sendable`.
/// - `visibleText(of:lines:)` returns the last `lines` lines of the visible screen as plain text (ANSI stripped).
/// - Errors: `HerdrError`.
public protocol PaneScreenReader: Sendable {
    func visibleText(of pane: PaneID, lines: Int) async throws -> String
}

/// IDs returned by `workspace.create`.
public struct CreatedWorkspace: Sendable, Hashable {
    public var workspace: WorkspaceID
    public var tab: TabID
    public var rootPane: PaneID

    public init(workspace: WorkspaceID, tab: TabID, rootPane: PaneID) {
        self.workspace = workspace
        self.tab = tab
        self.rootPane = rootPane
    }
}

/// IDs returned by `tab.create`.
public struct CreatedTab: Sendable, Hashable {
    public var tab: TabID
    public var rootPane: PaneID

    public init(tab: TabID, rootPane: PaneID) {
        self.tab = tab
        self.rootPane = rootPane
    }
}

/// Screen corner of a Herdr notification.
public enum HerdrNotificationPosition: String, Sendable, Hashable, Codable {
    case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"
}

/// Sound Herdr plays with a notification.
public enum HerdrNotificationSound: String, Sendable, Hashable, Codable {
    case none, done, request
}

public protocol ShellSessionCommands: PaneKeyInput {
    func markSeen(pane: PaneID) async throws

    func createWorkspace(cwd: String?, label: String?, focus: Bool) async throws -> CreatedWorkspace
    func renameWorkspace(_ workspace: WorkspaceID, to label: String) async throws
    func closeWorkspace(_ workspace: WorkspaceID) async throws
    /// Moves a workspace to `insertIndex`: the slot in the current workspace order (0...count, count = last), counted
    /// before the workspace leaves its place. Herdr renumbers every workspace (`workspace.move`).
    func moveWorkspace(_ workspace: WorkspaceID, to insertIndex: Int) async throws

    func createTab(in workspace: WorkspaceID, cwd: String?, label: String?, focus: Bool) async throws -> CreatedTab
    func renameTab(_ tab: TabID, to label: String) async throws
    func closeTab(_ tab: TabID) async throws
    /// Moves a tab within its workspace to `insertIndex`, counted as for `moveWorkspace` (`tab.move`). Herdr has no
    /// method to move a tab to another workspace.
    func moveTab(_ tab: TabID, to insertIndex: Int) async throws

    /// Renames a pane; nil clears the label.
    func renamePane(_ pane: PaneID, to label: String?) async throws
    func closePane(_ pane: PaneID) async throws
}

/// Mutations of Herdr session state.
///
/// Contract:
/// - Thread safety: `Sendable`, callable from any task.
/// - Fire and confirm: each call returns after the server applied the change. The resulting state reaches
///   `HerdrSessionStore.snapshot` through the event stream afterwards; callers never patch local state themselves.
/// - `focus: false` (default) never steals focus from the Herdr TUI.
/// - Closes skip the TUI confirmation dialog; callers confirm destructive actions in their own UI.
/// - Focus is one server-wide state shared by every attached Herdr client (TUIs and API clients): focusing moves
///   the selection in all of them and marks every finished agent of the target tab as seen (done becomes idle).
///   `focus(workspace:)` selects the workspace's active tab and that tab's focused pane.
/// - `markSeen(pane:)` marks one pane seen (done becomes idle) through `pane.mark_seen`, which leaves the focus of
///   every client alone. Stock Herdr 0.9.5 lacks the method (it exists only in the local Herdr build); there the call
///   falls back to `focus(pane:)`, which moves every attached client and marks the whole tab seen.
/// - Errors: `HerdrError`; unknown IDs surface as `.server`.
public protocol HerdrCommands: ShellSessionCommands, PaneInput {
    func focus(workspace: WorkspaceID) async throws
    func focus(tab: TabID) async throws
    func focus(pane: PaneID) async throws

    /// Splits `pane`; returns the new pane. `ratio` is the share of the new pane (0...1), nil for Herdr default.
    func splitPane(_ pane: PaneID, direction: SplitDirection, ratio: Double?, cwd: String?, focus: Bool) async throws
        -> PaneID
    /// Exchanges the places of two panes in the split tree of their tab (`pane.swap`); sizes stay with the places.
    func swapPanes(_ source: PaneID, _ target: PaneID) async throws

    /// Shows a Herdr notification (`notification.show`); nil options use the Herdr defaults.
    func showNotification(
        title: String, body: String?, position: HerdrNotificationPosition?, sound: HerdrNotificationSound?
    ) async throws
}
