import AgentKit
import AppKit
import HerdrKit
import KeymapKit
import PerfKit
import ShellKit
import SwiftUI

package struct ShellCommandError: LocalizedError {
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

/// A Herdr entity a context menu or command acts on.
enum HerdrTarget: Hashable {
    case workspace(WorkspaceID)
    case tab(TabID)
    case pane(PaneID)
}

/// State and command handling of one window: split layout, sidebar visibility and search, pending dialogs, Herdr
/// prefix mode. Commands from the menu bar, key bindings and context menus all end in `perform` or the target
/// methods, so each path behaves the same.
@MainActor @Observable
final class WindowModel {
    var layout: SplitLayout {
        didSet {
            // Guarded: an assignment notifies observers even when the value is equal.
            if layout.arrangement != arrangement { arrangement = layout.arrangement }
            dialogs.layoutChanged(layout)
            let previous = Dictionary(oldValue.splits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for split in layout.splits {
                guard let pane = split.pane, previous[split.id]?.pane != pane || previous[split.id]?.mode != split.mode
                else { continue }
                PaneSwitchProbe.began(pane, chat: split.mode == .chat && navigator.hasChat(pane))
            }
            let splits = Set(layout.splits.map(\.id))
            // Guarded: `transcripts` is observed by every chat, and a divider drag changes `layout` on each step.
            if splits != Set(oldValue.splits.map(\.id)) { transcripts.retain(splits: splits); chatViews.retain(splits: splits) }
            revealChangedPanes(from: oldValue)
            let shown = layout.focusedSplit
            let before = oldValue.focusedSplit
            if shown.pane != before.pane || shown.draftWorkspace != before.draftWorkspace {
                sidebarSelection.clear()
            }
            if shown.pane != before.pane {
                if sessionSwitcher != nil { sessionSwitcher = nil }
                showForSeen()
                recentPanes.shown(focusedPane)
            }
            if layout.focused != oldValue.focused {
                // A half-typed sequence belongs to the split it started in.
                dispatcher.reset()
            }
            // Changes that widen the splits and refuse without room go through `changeLayoutWithRoom` first.
            if layout.visibleSplits != oldValue.visibleSplits { scheduleRoom() }
            guard shown.id != before.id || shown.pane != before.pane || shown.mode != before.mode else { return }
            // The pane the focused split now shows takes the keyboard once its key view is in the window.
            pendingKeyFocus.request(focusedPane)
            moveKeyFocus()
        }
    }
    /// `layout` without column widths. Views that show panes, modes or focus read it, so dragging a divider leaves
    /// them alone.
    private(set) var arrangement: SplitLayout
    /// Sidebar mode: the split view shows its column only when expanded; each split shows a status strip and its
    /// dock (`SplitDock`) when the mode is `.dock`.
    var sidebar: SidebarMode = .expanded {
        didSet {
            // The expanded column takes width from the splits.
            if sidebar != oldValue { scheduleRoom() }
            sidebarAnimates = !isRestoringSidebar
            guard sidebar != .dock else { return }
            updateReveal { reveals, _ in reveals.dismiss() }
        }
    }
    /// Width of the expanded sidebar in points, set by dragging the sidebar divider; restored per window.
    var sidebarWidth = Double(SplitShellController.sidebarIdeal)
    /// The latest sidebar change animates; false after state restoration, which shows the restored sidebar at once.
    @ObservationIgnored private(set) var sidebarAnimates = true
    @ObservationIgnored private var isRestoringSidebar = false
    /// Open dock per split.
    private(set) var reveals = SplitReveals()
    /// Main conversation or subagent transcript shown per chat; kept while a split shows other panes.
    var transcripts = TranscriptNavigation()
    /// Built chat views per split, kept while hidden.
    @ObservationIgnored let chatViews = ChatViewCache()
    /// Workspace sections collapsed in both the sidebar and the dock.
    var collapsedWorkspaces: Set<WorkspaceID> = []
    /// Entity whose rename dialog is open, and the text field value.
    var renaming: HerdrTarget?
    var renameText = ""
    /// Workspace whose new tab is being named, as the Herdr TUI asks before creating a tab; the name is `renameText`.
    var namingTab: WorkspaceID?
    /// Entities whose close confirmation is open; empty while none is.
    var closing: [HerdrTarget] = []
    /// Pane rows selected in the sidebar beyond the pane of the focused split.
    var sidebarSelection = SidebarSelection()
    let sidebarPreviews = SidebarPreviews()
    var pendingPrefix: KeyChord? { dispatcher.pendingPrefix }
    /// Open command bar (pane picker, quick switcher and command palette); nil while closed.
    private(set) var commandBar: CommandBar?
    /// Frame of each shown split column in the global coordinates of the window content, as the shell host lays it out;
    /// places the command bar over its target split.
    var splitFrames: [Split.ID: CGRect] = [:]
    /// Flock retains history for all open sessions. The command bar shows only the most recent ones.
    @ObservationIgnored private var recentPanes: RecentPanes
    private(set) var sessionSwitcher: SessionSwitcher?
    /// Last failed command, shown in the window until the next command.
    var commandError: String?

    /// Identity for link routing.
    @ObservationIgnored let id = UUID()
    @ObservationIgnored let services: AppServices
    @ObservationIgnored let sessions: (any SessionWindow)?
    @ObservationIgnored weak var window: NSWindow?
    /// The window is the key window of the active app; its terminal mirrors then claim control of their panes from
    /// other windows (`TerminalControlLeases`).
    private(set) var isAttended = false
    @ObservationIgnored var openSettings: () -> Void = {}
    /// Returns false when no toolbar title can anchor the session editor.
    @ObservationIgnored var renameSession: (PaneID) -> Bool = { _ in false }
    @ObservationIgnored private var monitor: Any?
    /// Mouse-down monitor that focuses the split under a click.
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var pendingTap: SplitTap?
    private var dispatcher = WindowKeyDispatcher<String>(herdr: SequenceMatcher([]), chat: ChatKeymap())
    /// When the pane of the focused split counts as seen; `markSeen` focuses the pane in Herdr.
    @ObservationIgnored private var seen = SeenDwell()
    /// Pending `seen.advance` at the dwell deadline.
    @ObservationIgnored private var seenTimer: Task<Void, Never>?
    /// Pending `reveals.advance` at the earliest dock deadline.
    @ObservationIgnored private var revealTimer: Task<Void, Never>?
    // The layout observer runs synchronously during a shortcut, even when global navigation stays in one workspace.
    @ObservationIgnored private var navigationScope: ShellCommand.SessionScope?
    /// Set while the app, not the user, picks the shown pane; such a pane is not focused in Herdr.
    @ObservationIgnored private var isAutomaticSelection = false
    /// Set while a restored or link layout replaces the layout; the replacement opens no dock.
    @ObservationIgnored private var isReplacingLayout = false
    /// Keymaps and prefix setting `dispatcher` was built for.
    @ObservationIgnored private var dispatcherSource: (
        keymap: Keymap, prefixEnabled: Bool, window: [String: [String]], chat: ChatKeymap, agent: AgentKeymap?
    )?
    /// Shows terminal dialogs of the agent (rewind picker, `/resume`, ...) of chat splits in the terminal.
    let dialogs: PaneTerminalDialogPresenter
    /// Receivers of Claude Code key routes, per chat split, with the content each belongs to.
    @ObservationIgnored private var chatTargets: [UUID: WeakChatTarget] = [:]
    /// Counts changes of `chatTargets`, so the agent menu observes registrations.
    private var chatTargetRegistrations = 0
    /// Root view of each split column; a first responder inside a column belongs to that split.
    @ObservationIgnored private var columns: [UUID: WeakColumn] = [:]
    /// Key window, sheet and app activation observers of `window`.
    @ObservationIgnored private var windowObservers: [any NSObjectProtocol] = []
    /// Prompt or terminal view that takes the keyboard in each split.
    @ObservationIgnored private var keyViews: [UUID: WeakView] = [:]
    /// Pane whose key view takes the keyboard once the focused split shows it in the window.
    @ObservationIgnored private var pendingKeyFocus = PendingKeyFocus()

    private struct WeakView {
        weak var view: NSView?
        /// Content the view shows.
        let content: SplitContent
    }

    private struct WeakChatTarget {
        weak var target: ChatKeyTarget?
        /// Content the chat shows. The chat view cache keeps a chat alive after its split shows other content, so a
        /// registration counts only while the split shows this content.
        let content: SplitContent
    }

    private struct WeakColumn {
        weak var view: NSView?
    }

    init(services: AppServices, layout: SplitLayout = SplitLayout()) {
        self.services = services
        sessions = services.makeSessionWindow?()
        recentPanes = RecentPanes(capacity: services.makeSessionWindow == nil ? RecentPanes.limit : .max)
        dialogs = PaneTerminalDialogPresenter { [services] pane in
            guard let session = services.agentSession(for: pane), let integration = services.integration(for: pane) else { return nil }
            return (session, integration.displayName)
        }
        self.layout = layout
        arrangement = layout.arrangement
        dialogs.model = self
        recentPanes.shown(layout.focusedSplit.pane)
        // Previous and next agent: the chats Herdr previous_agent and next_agent show next.
        chatViews.neighbors = { [weak self] pane in
            guard let self else { return (nil, nil) }
            let navigator = self.visibleNavigator
            let chat = { (offset: Int) in navigator.agentPane(offset: offset, from: pane).flatMap { navigator.hasChat($0) ? $0 : nil } }
            return (chat(-1), chat(1))
        }
        chatViews.preload = { [weak self] pane in
            guard let self, let session = self.services.agentSession(for: pane) else { return }
            self.services.chatFeeds.preload(session)
        }
    }

    private var snapshot: SessionSnapshot { services.session.snapshot }
    private var navigator: SessionNavigator { SessionNavigator(snapshot, agents: services.agentSupport) }
    var visibleNavigator: SessionNavigator {
        SessionNavigator(snapshot, agents: services.agentSupport, collapsedWorkspaces: collapsedWorkspaces)
    }
    var focusedPane: PaneID? { arrangement.focusedSplit.pane }

    var focusedWorkspace: WorkspaceID? {
        arrangement.focusedSplit.launcherWorkspace ?? focusedPane.flatMap(snapshot.pane)?.workspaceID
    }

    func draftDirectory(_ workspace: WorkspaceID) -> String? {
        sessions?.draftDirectory(workspace, focused: arrangement.focusedSplit.draftWorkspace == workspace)
    }

    private func indexedWorkspace(_ index: Int) -> WorkspaceID? {
        if sessions == nil { return visibleNavigator.workspace(at: index) }
        let workspaces = snapshot.orderedWorkspaces
        guard index > 0, index <= workspaces.count else { return nil }
        return workspaces[index - 1].id
    }

    func toggleCollapse(_ workspace: WorkspaceID) {
        if collapsedWorkspaces.remove(workspace) == nil { collapsedWorkspaces.insert(workspace) }
    }

    func showWorkspace(_ id: WorkspaceID) {
        if let pane = representativePane(of: id) {
            show(pane)
        } else if sessions != nil, snapshot.workspace(id) != nil {
            if draftDirectory(id) != nil { newTab(in: id) }
            else { layout.showLanding(id) }
        }
    }

    func focusedTarget(_ level: HerdrTarget.Level) -> HerdrTarget? {
        switch level {
        case .workspace: focusedWorkspace.map(HerdrTarget.workspace)
        case .tab: focusedPane.flatMap(snapshot.pane).map { .tab($0.tabID) }
        case .pane: focusedPane.flatMap(snapshot.pane).map { .pane($0.id) }
        }
    }

    func isEnabled(_ command: ShellCommand) -> Bool {
        switch command {
        case .closeSplit, .newSplit, .toggleSidebar, .quickSwitch, .commandPalette, .openSettings, .copyPlainText, .newWorkspace, .focusSplit, .selectWorkspace,
             .selectWorkspaceIndex, .selectAgent, .selectAgentIndex, .selectWaitingAgent:
            true
        case .newTab, .renameWorkspace, .closeWorkspace, .toggleWorkspaceCollapse: focusedWorkspace != nil
        case .toggleAllWorkspacesCollapse: !snapshot.workspaces.isEmpty
        case .resetFontSizes: services.theme != services.themeWithDefaultFontSizes
        case let .resizeFonts(points): services.theme.resizingFonts(by: Double(points)) != nil
        case let .cycleSession(target, _), let .selectSessionIndex(target, _): sessions != nil && (!target.inWorkspace || focusedWorkspace != nil)
        case .cycleRecentSession: sessions != nil && snapshot.panes.contains { $0.id != focusedPane }
        case .closePane: !closePaneTargets.isEmpty
        case .closeWindow: window != nil
        case .searchMessages: sessions != nil
        case .findInChat: sessions != nil && hasFocusedChat
        case .findNext, .findPrevious: focusedSearch?.isOpen == true
        case .generateSessionTitle: focusedPane.map { sessions?.canGenerateTitle($0) == true } ?? false
        case .copySessionID: focusedPane.flatMap { sessions?.sessionID($0) } != nil
        case .reopenSession: sessions?.canReopenSession == true
        case .toggleZoom: arrangement.splits.count > 1
        case .toggleChatTerminal: sessions == nil && (focusedPane.map(navigator.hasChat) ?? false)
        case .herdrSplit(.down), .focusInHerdr: sessions == nil && focusedPane.flatMap(snapshot.pane) != nil
        case let .moveWorkspace(offset): focusedTarget(.workspace).flatMap { plannedMove($0, by: offset) } != nil
        case let .moveTab(offset): focusedTarget(.tab).flatMap { plannedMove($0, by: offset) } != nil
        default: focusedPane.flatMap(snapshot.pane) != nil
        }
    }

    func perform(_ command: ShellCommand) {
        commandError = nil
        if var bar = commandBar, case let .focusSplit(offset) = command {
            // The bar follows focus to the next split and keeps its query (`CommandBar.retarget`).
            layout.cycleFocus(by: offset)
            bar.retarget(to: layout.focusedSplit, in: commandBarContext)
            commandBar = bar
            return
        }
        // ⌘P and ⇧⌘P switch an open bar between quick open and commands.
        if let bar = commandBar {
            if command == .commandPalette, bar.mode != .commands { return showCommands() }
            if command == .quickSwitch, bar.mode == .commands { return showQuickOpen() }
        }
        if commandBar != nil && command != .searchMessages {
            closeCommandBar()
            // ⌘P and ⇧⌘P toggle the bar; ⌘W closes the bar the way esc does, so a new empty split goes and no other split.
            if command == .quickSwitch || command == .commandPalette || command == .closeSplit { return }
        }
        let nav = visibleNavigator
        switch command {
        case .newSplit:
            let home = focusedWorkspace
            guard changeLayoutWithRoom({ $0.addSplit(showing: nil) }) else { return }
            openCommandBar(CommandBar(target: layout.focused, purpose: .fillNewSplit, home: home, current: nil))
        case .quickSwitch:
            openCommandBar(CommandBar(
                target: layout.focused, purpose: .switchFocused, home: focusedWorkspace,
                current: focusedPane
            ))
        case .commandPalette:
            perform(.quickSwitch)
            showCommands()
        case .closeWindow:
            window?.performClose(nil)
        case .closeSplit:
            if !layout.closeFocused() { window?.performClose(nil) }
        case let .focusSplit(offset): layout.cycleFocus(by: offset)
        // Unzooming shows every split again, which may need more room than the screen has.
        case .toggleZoom: changeLayoutWithRoom { $0.toggleZoom() }
        case .toggleChatTerminal:
            guard sessions == nil else { return }
            let split = layout.focusedSplit
            layout.setMode(split.mode == .chat ? .terminal : .chat, of: split.id)
        case let .herdrSplit(direction):
            guard sessions == nil || direction == .right, let pane = focusedPane else { return }
            // The pane would show in a new split; without room for one, Herdr creates no pane either.
            guard hasRoom(for: { $0.addSplit(showing: nil, mode: createdSplitMode) }) else {
                commandError = Self.noRoom
                return
            }
            run("Split pane") { [services] in
                let created: PaneID
                if let herdr = services.herdrCommands {
                    created = try await herdr.splitPane(pane, direction: direction, ratio: nil, cwd: nil, focus: false)
                } else {
                    // Flock owns the split layout locally. Each terminal occupies a separate tab.
                    guard let current = services.session.snapshot.pane(pane) else {
                        throw ShellCommandError("Couldn't split pane: session closed")
                    }
                    created = try await services.commands.createTab(
                        in: current.workspaceID, cwd: nil, label: nil, focus: false
                    ).rootPane
                }
                self.showCreated(created, inNewSplit: true)
            }
        case .newTab: if case let .workspace(id)? = focusedTarget(.workspace) { newTab(in: id) }
        case let .cycleRecentSession(offset): cycleRecentSession(offset, holdingControl: false)
        case .searchMessages:
            if commandBar == nil, let search = focusedSearch, search.isOpen {
                search.close()
                showMessages(query: search.query)
            } else {
                showMessages()
            }
        case .findInChat:
            guard let search = focusedSearch else { return }
            window?.makeFirstResponder(nil)
            search.open()
        case .findNext: focusedSearch?.next()
        case .findPrevious: focusedSearch?.previous()
        case .generateSessionTitle:
            if let focusedPane { sessions?.generateTitle(focusedPane) }
        case .copySessionID:
            if let focusedPane { sessions?.copySessionID(focusedPane) }
        case .reopenSession: sessions?.reopenSession()
        case .newWorkspace: newWorkspace()
        case .renameTab: focusedTarget(.tab).map(beginRename)
        case .renameWorkspace: focusedTarget(.workspace).map(beginRename)
        case .renamePane: focusedTarget(.pane).map(beginRename)
        case .closeTab: if let target = focusedTarget(.tab) { requestClose([target]) }
        case .closeWorkspace: if let target = focusedTarget(.workspace) { requestClose([target]) }
        case .closePane: requestClose(closePaneTargets)
        case let .moveWorkspace(offset): focusedTarget(.workspace).map { apply(plannedMove($0, by: offset)) }
        case let .moveTab(offset): focusedTarget(.tab).map { apply(plannedMove($0, by: offset)) }
        case let .selectWorkspace(offset):
            nav.workspace(offset: offset, from: focusedPane).map(showWorkspace)
        case let .selectWorkspaceIndex(index): indexedWorkspace(index).map(showWorkspace)
        case let .selectTab(offset): nav.tab(offset: offset, from: focusedPane).flatMap(representativePane).map(show)
        case let .selectTabIndex(index): nav.tab(at: index, from: focusedPane).flatMap(representativePane).map(show)
        case let .selectAgent(offset):
            nav.agentPane(offset: offset, from: focusedPane, launcher: arrangement.focusedSplit.launcherWorkspace).map(show)
        case let .cycleSession(target, offset):
            if let pane = nav.cycle(target, offset: offset, from: focusedPane, launcher: arrangement.focusedSplit.launcherWorkspace) {
                navigate(to: pane, scope: target)
            }
        case let .selectSessionIndex(scope, index):
            let rows = nav.numberedPanes(scope, workspace: focusedWorkspace)
            if rows.indices.contains(index - 1) { navigate(to: rows[index - 1], scope: scope) }
        case let .selectAgentIndex(index): nav.agentPane(at: index).map(show)
        case .selectWaitingAgent:
            nav.agentPane(offset: 1, from: focusedPane, launcher: arrangement.focusedSplit.launcherWorkspace) {
                activity(of: $0) == .waitingOnUser
            }.map(show)
        case .toggleSidebar:
            let mode = sidebar.toggled(.current)
            withAnimation { changeSidebar(to: mode) }
        case .toggleWorkspaceCollapse: focusedWorkspace.map(toggleCollapse)
        case .toggleAllWorkspacesCollapse:
            let all = Set(snapshot.workspaces.map(\.id))
            collapsedWorkspaces = all.isSubset(of: collapsedWorkspaces) ? [] : all
        case .resetFontSizes: services.resetFontSizes()
        case let .resizeFonts(points): services.resizeFonts(by: Double(points))
        case .openSettings: openSettings()
        case .copyPlainText: PlainTextCopy.perform()
        case .openInTerminal: focusedTarget(.pane).map(openInTerminal)
        case .focusInHerdr: focusedTarget(.pane).map(focusInHerdr)
        }
    }

    /// Feeds an event to the split docks and schedules their next change. Without docks (sidebar expanded, or
    /// collapsed to nothing) every dock stays closed.
    func updateReveal(_ event: (inout SplitReveals, TimeInterval) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        var next = reveals
        if sidebar == .dock { event(&next, now) } else { next.dismiss() }
        next.retain(Set(layout.visibleSplits.map(\.id)))
        // `SplitDock` animates the change. An animated transaction here would flush pending view updates inside the
        // write, when the split content changed in the same layout change, and the dock would read the old state.
        if next != reveals { reveals = next }
        revealTimer?.cancel()
        revealTimer = schedule(at: reveals.deadline, from: now) { $0.updateReveal { $0.advance(to: $1) } }
    }

    /// Opens the dock over each visible split that shows another pane than in `old`
    /// (`SplitLayout.splitsShowingOtherPane`). The automatic first pane of a window, restored and link layouts open
    /// none.
    private func revealChangedPanes(from old: SplitLayout) {
        guard sidebar == .dock, isRestored, !isAutomaticSelection, !isReplacingLayout else { return }
        var changed = layout.splitsShowingOtherPane(than: old)
        if navigationScope != nil, old.focused != layout.focused, changed.isEmpty {
            changed = [layout.focused]
        }
        guard !changed.isEmpty else { return }
        let hold = sessions == nil ? nil : SidebarSwitch.duration()
        let local = navigationScope?.inWorkspace == true
        updateReveal { reveals, now in
            for split in changed { reveals.navigated(split, at: now, hold: hold, workspaceOnly: local) }
        }
    }

    private func navigate(to pane: PaneID, scope: ShellCommand.SessionScope) {
        navigationScope = scope
        defer { navigationScope = nil }
        show(pane)
    }

    /// A click on `pane` in the dock of split `split`: the split takes focus and shows the pane; the dock stays open
    /// while the pointer is on it.
    func dockClicked(_ pane: PaneID, in split: UUID) {
        layout.focus(split)
        show(pane, target: .focusedSplit)
        updateReveal { $0.chosePane(in: split, at: $1) }
    }

    /// Runs `action` at `deadline` (seconds of `systemUptime`); nil schedules nothing.
    private func schedule(
        at deadline: TimeInterval?, from now: TimeInterval, _ action: @escaping @MainActor (WindowModel) -> Void
    ) -> Task<Void, Never>? {
        guard let deadline else { return nil }
        return Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline - now)))
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }

    /// Shows `pane` in the focused split, or focuses a split already showing it, per the `RevealTarget` setting.
    func show(_ pane: PaneID) { show(pane, target: .current) }

    /// Pane a chosen workspace or tab shows: the one this window showed there last, else Herdr focus.
    private func representativePane(of workspace: WorkspaceID) -> PaneID? {
        navigator.representativePane(of: workspace, recent: recentPanes.panes)
    }

    private func representativePane(of tab: TabID) -> PaneID? {
        navigator.representativePane(of: tab, recent: recentPanes.panes)
    }

    func show(_ pane: PaneID, target: RevealTarget) {
        let alreadyFocused = focusedPane == pane
        layout.reveal(pane, target: target)
        if alreadyFocused, sessions != nil { showForSeen() }
    }

    /// Shows `pane`, picked in the sidebar list; the pane takes the keyboard.
    func pick(_ pane: PaneID) {
        show(pane)
        // A pane the focused split shows already changes no layout, so no layout change requested the keyboard.
        guard focusedPane == pane else { return }
        pendingKeyFocus.request(pane)
        moveKeyFocus()
    }

    // Flock always follows the session type. Forcing terminal mode would hide a later agent in the same split.
    private var createdSplitMode: SplitMode { sessions == nil ? .terminal : .chat }

    /// Shows a pane the user just created, in the focused split or a new split right of it. The content of the pane
    /// takes the keyboard once its key view is in the window (`PendingKeyFocus`), also after a closing dialog.
    private func showCreated(_ pane: PaneID, inNewSplit: Bool = false) {
        // The focused split may show the pane already (Herdr event before the reply), which changes no layout.
        pendingKeyFocus.request(pane)
        if !inNewSplit || !changeLayoutWithRoom({ $0.addSplit(showing: pane, mode: createdSplitMode) }) { show(pane) }
    }

    /// Window with a single empty split.
    private var isEmpty: Bool { arrangement.splits.count == 1 && focusedPane == nil && focusedWorkspace == nil }

    /// Layout `fillEmptyWindow` chose; a link may replace the layout while the window still shows it.
    @ObservationIgnored private var autoFilledLayout: SplitLayout?
    /// True once the window took its restored or link layout; before that, nothing fills the window.
    @ObservationIgnored var isRestored = false
    @ObservationIgnored private var wantsKey = false

    /// A link may replace the layout: the window is empty or still shows its automatic first pane.
    var isReplaceable: Bool { isEmpty || layout == autoFilledLayout }

    /// Takes the sidebar mode that state restoration delivered after the window appeared, without a transition.
    func restoreSidebar(_ mode: SidebarMode) {
        isRestoringSidebar = true
        defer { isRestoringSidebar = false }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { sidebar = mode }
    }

    /// Takes the layout that state restoration delivered after the window appeared, unless the window already shows
    /// a layout the user or a link chose.
    func restoreLayout(_ layout: SplitLayout) {
        guard isReplaceable else { return }
        replaceLayout(with: layout)
    }

    /// Shows the layout of a link in place of the current one.
    func adopt(_ layout: SplitLayout) { replaceLayout(with: layout) }

    /// Shows a window Relaunch saved: its layout and sidebar, without a sidebar transition.
    func adopt(_ saved: RelaunchWindow) {
        replaceLayout(with: saved.layout)
        restoreSidebar(SidebarMode(collapsed: saved.sidebarCollapsed, preference: .current))
        sidebarWidth = saved.sidebarWidth
    }

    private func replaceLayout(with layout: SplitLayout) {
        isReplacingLayout = true
        defer { isReplacingLayout = false }
        self.layout = layout
        autoFilledLayout = nil
    }

    /// Makes the window key and front, once the window exists. Does not activate the app.
    func makeKey() {
        if let window { Self.makeKey(window) } else { wantsKey = true }
    }

    /// `makeKeyAndOrderFront` on a background window of an inactive app activates the app, which takes the keyboard
    /// from the app the user works in; ordering and making key separately does not.
    private static func makeKey(_ window: NSWindow) {
        if NSApp.isActive {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
            window.makeKey()
        }
    }

    /// False, with the reason in `commandError`, when the live snapshot lacks a pane. Before the first snapshot
    /// every pane passes; splits of panes that turn out missing show the pane picker.
    func checkExists(_ panes: [PaneID]) -> Bool {
        guard case .live = services.session.connection else { return true }
        let missing = panes.filter { snapshot.pane($0) == nil }
        guard !missing.isEmpty else { return true }
        let kind = sessions == nil ? "Herdr pane" : "open Flock session"
        commandError = "Cannot open link: no \(kind) \(missing.map(\.rawValue).joined(separator: ", "))."
        return false
    }

    /// Shows a first pane (preferring panes with a chat) in a new window whose only split is empty.
    func fillEmptyWindow() {
        guard isRestored, isEmpty, let pane = visibleNavigator.nextPane(after: nil, excluding: []) else { return }
        isAutomaticSelection = true
        show(pane)
        isAutomaticSelection = false
        autoFilledLayout = layout
    }

    /// Starts the `SeenDwell` of the pane the focused split now shows. Restored layouts and the automatic first pane
    /// get no dwell: the user did not open them.
    private func showForSeen() {
        let openedByUser = isRestored && !isAutomaticSelection
        updateSeen { $0.show(focusedPane, openedByUser: openedByUser, at: $1); return nil }
    }

    /// The user typed, sent or clicked in split `split`; the pane of the focused split counts as seen at once.
    func paneInteracted(in split: UUID) {
        guard split == layout.focused, let pane = focusedPane else { return }
        updateSeen { dwell, _ in dwell.interacted(with: pane) }
    }

    func setReadDelay(_ seconds: TimeInterval) {
        updateSeen { $0.setDelay(seconds, at: $1); return nil }
    }

    func paneFinished(_ pane: PaneID) {
        let manual = services.session.manuallyUnread.contains(pane)
        updateSeen { dwell, now in
            if manual { dwell.markedUnread(pane) }
            else { dwell.finished(pane, at: now) }
            return nil
        }
    }

    /// Whether the window is the key window of the active app, after a change of either.
    private func attentionChanged() {
        let attended = NSApp.isActive && window?.isKeyWindow == true
        if isAttended != attended { isAttended = attended }
        updateSeen { $0.attention(attended, at: $1); return nil }
    }

    /// Feeds an event to `seen`, marks a pane it reports seen in Herdr, and schedules the end of the dwell.
    private func updateSeen(_ event: (inout SeenDwell, TimeInterval) -> PaneID?) {
        let now = ProcessInfo.processInfo.systemUptime
        if let pane = event(&seen, now) { markSeen(pane) }
        seenTimer?.cancel()
        seenTimer = schedule(at: seen.deadline, from: now) { $0.updateSeen { $0.advance(to: $1) } }
    }

    /// Marks the finished agent of `pane` seen in Herdr (`HerdrSeenSync`).
    private func markSeen(_ pane: PaneID) {
        let enabled = UserDefaults.standard.object(forKey: PreferenceKey.markSeenInHerdr) as? Bool ?? true
        guard let pane = HerdrSeenSync.paneToMarkSeen(pane, in: snapshot, enabled: enabled) else { return }
        run(sessions == nil ? "Mark pane seen in Herdr" : "Mark session seen") { [services] in try await services.commands.markSeen(pane: pane) }
    }

    func activity(of pane: Pane) -> PaneActivity {
        services.activity(of: pane, agent: snapshot.agent(in: pane.id))
    }

    // MARK: Targeted actions (context menus and dialogs)

    func beginRename(_ target: HerdrTarget) {
        if case let .pane(pane) = target, sessions != nil, renameSession(pane) { return }
        renameText = switch target {
        case let .workspace(id): snapshot.workspace(id)?.label ?? ""
        case let .tab(id): snapshot.tab(id)?.label ?? ""
        case let .pane(id): snapshot.pane(id)?.label ?? ""
        }
        renaming = target
    }

    func commitRename() {
        guard let target = renaming else { return }
        renaming = nil
        let label = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Rename") { [services] in
            switch target {
            case let .workspace(id): try await services.commands.renameWorkspace(id, to: label)
            case let .tab(id): try await services.commands.renameTab(id, to: label)
            case let .pane(id): try await services.commands.renamePane(id, to: label.isEmpty ? nil : label)
            }
        }
    }

    var closePaneTargets: [HerdrTarget] {
        sessions == nil ? focusedPaneTargets : archiveTargets
    }

    var archiveTargets: [HerdrTarget] {
        if sidebarSelection.isMultiple {
            return navigator.orderedPanes.compactMap { sidebarSelection.panes.contains($0.id) ? .pane($0.id) : nil }
        }
        return focusedPaneTargets
    }

    private var focusedPaneTargets: [HerdrTarget] {
        guard let target = focusedTarget(.pane) else { return [] }
        return [target]
    }

    func requestClose(_ targets: [HerdrTarget]) {
        guard !targets.isEmpty else { return }
        if HerdrTarget.requiresConfirmation(targets, nativeSessions: sessions != nil) {
            closing = targets
        } else {
            close(targets)
        }
    }

    func commitClose() {
        let targets = closing
        closing = []
        close(targets)
    }

    private func close(_ targets: [HerdrTarget]) {
        guard !targets.isEmpty else { return }
        if let sessions, targets.count > 1 {
            let panes = targets.compactMap { target -> PaneID? in
                guard case let .pane(id) = target else { return nil }
                return id
            }
            if panes.count == targets.count {
                run("Archive") { [self] in
                    try await archiveSelection(panes) { try await sessions.archiveSessions($0) }
                }
                return
            }
        }
        sidebarSelection.clear()
        run("Close") { [services] in
            for target in targets {
                switch target {
                case let .workspace(id): try await services.commands.closeWorkspace(id)
                case let .tab(id): try await services.commands.closeTab(id)
                case let .pane(id): try await services.commands.closePane(id)
                }
            }
        }
    }

    func archiveSelection(_ panes: [PaneID], using archive: @MainActor ([PaneID]) async throws -> Void) async throws {
        try await archive(panes)
        if sidebarSelection.panes == Set(panes) { sidebarSelection.clear() }
    }

    /// Close targets of a context menu on the row of `pane`: every selected pane when the selection holds it.
    func closeTargets(clicked pane: PaneID) -> [HerdrTarget] {
        sidebarSelection.targets(clicked: pane, order: navigator.orderedPanes.map(\.id)).map(HerdrTarget.pane)
    }

    // MARK: Reordering

    /// Move of `target` by `offset` sidebar places (negative = up): a Herdr move for workspaces and tabs, a swap with
    /// the neighbour in layout order for panes. Nil at either end.
    func plannedMove(_ target: HerdrTarget, by offset: Int) -> SidebarMove? {
        let snapshot = snapshot
        switch target {
        case let .workspace(id):
            return Reorder.insertIndex(moving: id, by: offset, in: snapshot.orderedWorkspaces.map(\.id))
                .map { .workspace(id, insertIndex: $0) }
        case let .tab(id):
            guard let workspace = snapshot.tab(id)?.workspaceID else { return nil }
            return Reorder.insertIndex(moving: id, by: offset, in: snapshot.tabs(in: workspace).map(\.id))
                .map { .tab(id, insertIndex: $0) }
        case let .pane(id):
            guard let tab = snapshot.pane(id)?.tabID else { return nil }
            return Reorder.swapTarget(moving: id, by: offset, in: snapshot.panes(in: tab).map(\.id)).map { .swap(id, $0) }
        }
    }

    /// Sends `move` to Herdr; the new order arrives with the session events.
    func apply(_ move: SidebarMove?) {
        guard let move else { return }
        run("Move") { [services] in
            switch move {
            case let .workspace(id, index): try await services.commands.moveWorkspace(id, to: index)
            case let .tab(id, index): try await services.commands.moveTab(id, to: index)
            case let .swap(pane, other):
                guard let herdr = services.herdrCommands else {
                    throw ShellCommandError("Couldn't swap panes: move the sessions instead")
                }
                try await herdr.swapPanes(pane, other)
            }
        }
    }

    func newTab(in workspace: WorkspaceID, fillingNewSplit: Bool = false, useWorkspaceDirectory: Bool = false) {
        if let sessions {
            collapsedWorkspaces.remove(workspace)
            sessions.beginDraft(workspace, useWorkspaceDirectory: useWorkspaceDirectory)
            layout.showDraft(workspace, fillingNewSplit: fillingNewSplit)
            return
        }
        renameText = ""
        namingTab = workspace
    }

    /// Creates the tab named in the dialog; an empty name leaves the label to Herdr.
    func commitNewTab() {
        guard let workspace = namingTab else { return }
        namingTab = nil
        let label = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Without a cwd, Herdr starts the tab in the directory of the active pane of `workspace`.
        let cwd = focusedPane.flatMap(snapshot.pane).flatMap { $0.workspaceID == workspace ? $0.foregroundCWD ?? $0.cwd : nil }
        run("New tab") { [services] in
            let created = try await services.commands.createTab(
                in: workspace, cwd: cwd, label: label.isEmpty ? nil : label, focus: false
            )
            self.showCreated(created.rootPane)
        }
    }

    /// Creates a workspace in the directory of the focused pane; a nil `label` leaves the label to Herdr.
    func newWorkspace(label: String? = nil) {
        if let sessions { return sessions.createWorkspace(directory: nil) }
        let cwd = focusedPane.flatMap(snapshot.pane).flatMap { $0.foregroundCWD ?? $0.cwd }
        run("New workspace") { [services] in
            let created = try await services.commands.createWorkspace(cwd: cwd, label: label, focus: false)
            self.showCreated(created.rootPane)
        }
    }

    // MARK: Command bar

    func chatSearch(at location: TranscriptNavigation.Location) -> ChatFind {
        let search = chatViews.views(of: location.split).find(for: location.pane)
        guard search.allChats == nil else { return search }
        search.allChats = { [weak self] query in
            self?.layout.focus(location.split)
            self?.showMessages(query: query)
        }
        search.didClose = { [weak self] in
            guard let self, layout.focused == location.split, focusedPane == location.pane, commandBar == nil else { return }
            window?.makeFirstResponder(focusedKeyView)
        }
        return search
    }

    private var focusedSearch: ChatFind? {
        guard sessions != nil, hasFocusedChat, let pane = focusedPane else { return nil }
        return chatSearch(at: .init(split: layout.focused, pane: pane))
    }

    func openMessage(_ hit: MessageHit, inNewSplit: Bool) {
        guard let bar = commandBar else { return }
        commandError = nil
        if hit.archived {
            closeCommandBar()
            sessions?.previewArchive(hit) { [weak self] in
                guard let self else { return }
                let target = CommandBar(target: layout.focused, purpose: .switchFocused, home: focusedWorkspace, current: focusedPane)
                revealMessage(hit, inNewSplit: inNewSplit, bar: target)
            }
        } else {
            revealMessage(hit, inNewSplit: inNewSplit, bar: bar)
        }
    }

    private func revealMessage(_ hit: MessageHit, inNewSplit: Bool, bar: CommandBar) {
        let pane = PaneID(rawValue: hit.sessionID)
        guard snapshot.pane(pane) != nil else {
            closeCommandBar()
            commandError = "Couldn’t open chat: session unavailable"
            return
        }
        perform(.show(pane, inNewSplit: inNewSplit), of: bar)
        guard focusedPane == pane, commandError == nil else { return }
        let location = TranscriptNavigation.Location(split: layout.focused, pane: pane)
        transcripts.select(nil, at: location)
        window?.makeFirstResponder(nil)
        chatSearch(at: location).jump(query: hit.needle, itemID: hit.itemID)
    }

    var commandBarContext: CommandBarContext {
        let activities = Dictionary(snapshot.panes.map { ($0.id, activity(of: $0)) }, uniquingKeysWith: { first, _ in first })
        let showsCommands = commandBar?.mode == .commands
        return CommandBarContext(
            navigator: navigator, activities: activities, recent: Array(recentPanes.panes.prefix(RecentPanes.limit)),
            isFlock: sessions != nil, commands: showsCommands ? paletteCommands.map(\.row) : [],
            recentCommands: showsCommands ? Self.recentCommands : []
        )
    }

    func workspaceDirectory(for bar: CommandBar) -> String? {
        guard bar.isWorkspacePath(in: commandBarContext) else { return nil }
        let base = bar.home.flatMap { sessions?.workspaceDirectory($0) }
        return DirectoryCompletion(workspace: base).workspacePath(bar.matches?.path ?? bar.query)
    }

    func suggestDirectories(for query: String, base: String?) async {
        let search = Task.detached(priority: .userInitiated) {
            if query == "." || query == ".." { return [query + "/"] }
            return DirectoryCompletion(workspace: base).suggestions(for: query)
        }
        let paths = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        guard !Task.isCancelled, commandBar?.query == query, commandBar?.wantsSuggestions == true else { return }
        commandBar?.setSuggestions(paths)
    }

    func showMessages(query: String? = nil) {
        guard sessions != nil else { return }
        if commandBar == nil { perform(.quickSwitch) }
        commandBar?.setMode(.messages)
        if let query { setCommandBarQuery(query) }
    }

    func showQuickOpen() { commandBar?.setMode(.quickOpen) }

    func showCommands() { commandBar?.setMode(.commands) }

    private static var recentCommands: [String] {
        get { UserDefaults.standard.stringArray(forKey: PreferenceKey.recentCommands) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: PreferenceKey.recentCommands) }
    }

    /// Closes the bar and runs palette command `id` in the target split.
    private func runCommand(_ id: String, of bar: CommandBar) {
        guard let command = paletteCommands.first(where: { $0.row.id == id && $0.row.unavailable == nil }) else { return }
        Self.recentCommands = RecentCommands.adding(id, to: Self.recentCommands)
        commandError = nil
        // A new empty split stays: availability was computed with the split in the layout.
        releaseCommandBar()
        bar.focusTarget(in: &layout)
        returnKeyFocus()
        command.run(self)
    }

    func searchMessages(_ request: CommandBar.MessageRequest) async {
        guard let sessions else { return }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let results = try await sessions.searchMessages(request.query, workspace: request.workspace, limit: request.limit)
            try Task.checkCancellation()
            commandBar?.receiveMessages(results, for: request, in: commandBarContext)
        } catch {
            guard !Task.isCancelled else { return }
            commandBar?.receiveMessages([], for: request, in: commandBarContext, error: error.localizedDescription)
        }
    }

    func setCommandBarQuery(_ query: String) { commandBar?.setQuery(query) }

    func selectCommandBarItem(_ item: CommandBarItem) { commandBar?.select(item) }

    /// Feeds a key to the command bar; false lets the search field handle the key.
    func commandBarKey(_ key: CommandBarKey) -> Bool {
        guard var bar = commandBar else { return false }
        let outcome = bar.handle(key, in: commandBarContext)
        commandBar = bar
        switch outcome {
        case .handled: return true
        case .passOn: return false
        case .dismiss: closeCommandBar()
        case let .perform(action): perform(action, of: bar)
        }
        return true
    }

    /// A click on a row; ⌘-click opens a pane in a new split, as ⌘↩ does.
    func pickCommandBarItem(_ item: CommandBarItem, inNewSplit: Bool) {
        guard let bar = commandBar else { return }
        guard let action = bar.action(for: item, inNewSplit: inNewSplit, in: commandBarContext) else { return }
        perform(action, of: bar)
    }

    /// Command bar button of split `split`: opens the bar over the split and focuses the split. With the bar open over
    /// another split, the bar moves to `split` and keeps its query, as on a focus change; with the bar open over `split`,
    /// closes the bar, as ⌘P does. A split outside the layout changes nothing.
    func toggleCommandBar(on split: Split.ID) {
        guard layout.splits.contains(where: { $0.id == split }) else { return }
        guard var bar = commandBar else {
            layout.focus(split)
            perform(.quickSwitch)
            return
        }
        guard bar.target != split else { return closeCommandBar() }
        layout.focus(split)
        bar.retarget(to: layout.focusedSplit, in: commandBarContext)
        commandBar = bar
    }

    /// Opens `bar`. The split key view (an AppKit prompt or terminal view) gives up the keyboard first: while it is first
    /// responder, the search field of the bar cannot take focus through `FocusState`.
    private func openCommandBar(_ bar: CommandBar) {
        commandBar = bar
        window?.makeFirstResponder(nil)
    }

    /// Closes the command bar without a pick; the key view of the target split takes the keyboard back.
    func closeCommandBar() {
        guard let bar = commandBar else { return }
        releaseCommandBar()
        bar.dismiss(in: &layout)
        returnKeyFocus()
    }

    private func perform(_ action: CommandBarAction, of bar: CommandBar) {
        switch action {
        case .allMessages: return showMessages()
        case let .run(id): return runCommand(id, of: bar)
        case let .showMessage(id, inNewSplit):
            guard let hit = bar.hits.first(where: { $0.sessionID == id }) else { return }
            return openMessage(hit, inNewSplit: inNewSplit)
        default: break
        }
        releaseCommandBar()
        switch action {
        case .allMessages, .showMessage, .run: return
        case let .showWorkspace(workspace, inNewSplit):
            if inNewSplit {
                guard changeLayoutWithRoom({
                    bar.focusTarget(in: &$0)
                    $0.addSplit(showing: nil)
                    $0.showLanding(workspace)
                }) else { return returnKeyFocus() }
            } else {
                bar.focusTarget(in: &layout)
                showWorkspace(workspace)
            }
            collapsedWorkspaces.remove(workspace)
        case let .show(pane, inNewSplit):
            if inNewSplit {
                guard changeLayoutWithRoom({ bar.show(pane, inNewSplit: true, in: &$0) }) else { return returnKeyFocus() }
            } else {
                bar.show(pane, inNewSplit: false, in: &layout)
            }
            if let workspace = snapshot.pane(pane)?.workspaceID { collapsedWorkspaces.remove(workspace) }
            returnKeyFocus()
        case let .expandWorkspace(workspace):
            bar.dismiss(in: &layout)
            collapsedWorkspaces.remove(workspace)
            updateReveal { $0.navigated(layout.focused, at: $1) }
            returnKeyFocus()
        case let .newTab(workspace):
            bar.focusTarget(in: &layout)
            returnKeyFocus()
            newTab(in: workspace, fillingNewSplit: bar.purpose == .fillNewSplit)
        case let .newWorkspace(label):
            bar.focusTarget(in: &layout)
            returnKeyFocus()
            if let sessions {
                sessions.createWorkspace(directory: workspaceDirectory(for: bar))
            } else {
                newWorkspace(label: label)
            }
        }
    }

    /// Marks the bar closed and takes the keyboard from its search field before the layout changes. `PendingKeyFocus`
    /// lets a text field keep the keyboard against a request, and the field stays first responder until SwiftUI
    /// removes the bar.
    private func releaseCommandBar() {
        commandBar = nil
        window?.makeFirstResponder(nil)
    }

    /// Hands the keyboard from the closed command bar to the key view of the focused split, also before the split
    /// view exists (`PendingKeyFocus`).
    private func returnKeyFocus() {
        if let pane = focusedPane { pendingKeyFocus.request(pane) }
        moveKeyFocus()
    }

    func focusInHerdr(_ target: HerdrTarget) {
        run("Focus in Herdr") { [services] in try await Self.focus(target, commands: services.herdrCommands) }
    }

    private func agentStatus(in pane: PaneID) -> SessionStatus? {
        guard let agent = snapshot.agent(in: pane), let id = services.agents.sessionID(of: agent) else { return nil }
        return services.chatFeeds.feed(for: id)?.visibleStatus
    }

    func sessionFolder(of pane: Pane) -> SessionFolderInfo? {
        guard sessions != nil, pane.agentSession != nil else { return nil }
        let status = agentStatus(in: pane.id)
        guard let path = status?.currentDirectory ?? pane.foregroundCWD ?? pane.cwd, path.hasPrefix("/") else { return nil }
        return SessionFolderInfo(
            pane: pane.id, path: path, project: pane.cwd ?? status?.projectDirectory ?? path,
            branch: status?.git?.branch, recent: status?.recentDirectories ?? [],
            workspace: snapshot.workspace(pane.workspaceID)?.label ?? (path as NSString).lastPathComponent,
            worktree: status?.worktree, agent: pane.displayAgent, version: status?.version,
            model: status?.setting(.model)?.displayValue ?? status?.contextModel,
            effort: status?.setting(.effort)?.displayValue
        )
    }

    func openInTerminal(_ target: HerdrTarget) {
        if let sessions {
            guard case let .pane(id) = target else { return }
            let current = agentStatus(in: id)?.currentDirectory ?? snapshot.pane(id)?.foregroundCWD
            run("Open in Terminal") {
                let directory = if let current { current } else { try await sessions.sessionDirectory(id) }
                try await TerminalOpener.open(directory: directory)
            }
            return
        }
        let settings = TerminalLaunchSettings.current
        run("Open in Terminal") { [services] in
            try await TerminalOpener.open(focus: { try await Self.focus(target, commands: services.herdrCommands) }, settings: settings)
        }
    }

    func openInFinder(_ directory: String) {
        run("Open in Finder") {
            _ = try await NSWorkspace.shared.open(URL(filePath: directory, directoryHint: .isDirectory), configuration: .init())
        }
    }

    func openInNewSplit(_ pane: PaneID) { changeLayoutWithRoom { $0.addSplit(showing: pane) } }

    func displayName(of target: HerdrTarget) -> String {
        switch target {
        case let .workspace(id): snapshot.workspace(id)?.label ?? id.rawValue
        case let .tab(id): snapshot.tab(id)?.label ?? id.rawValue
        case let .pane(id): snapshot.pane(id).map { PaneRow.title(of: $0, agent: snapshot.agent(in: id), agents: services.agentSupport) } ?? id.rawValue
        }
    }

    private static func focus(_ target: HerdrTarget, commands: (any HerdrCommands)?) async throws {
        // Flock focus belongs to each window. Only Herdr synchronizes focus across clients.
        guard let commands else { return }
        switch target {
        case let .workspace(id): try await commands.focus(workspace: id)
        case let .tab(id): try await commands.focus(tab: id)
        case let .pane(id): try await commands.focus(pane: id)
        }
    }

    private func run(_ action: String, _ body: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await body() } catch { commandError = "\(action) failed: \(error.localizedDescription)" }
        }
    }

    // MARK: Split Widths

    /// A deferred `makeRoom` is queued.
    @ObservationIgnored private var roomScheduled = false
    /// Visible frame of the screen the window is on; nil before the window exists.
    private(set) var visibleScreen: CGRect?

    /// Narrowest width of the content of `split` (`SplitWidths`).
    func minimumWidth(of split: Split, sidebar mode: SidebarMode? = nil) -> Double {
        SplitWidths.minimum(of: split, snapshot: snapshot, agents: services.agentSupport, theme: services.theme, docked: (mode ?? sidebar) == .dock)
    }

    /// Narrowest width of the split columns of `layout` together.
    func minimumDetailWidth(of layout: SplitLayout, sidebar mode: SidebarMode? = nil) -> Double {
        layout.minimumWidth(divider: Double(SplitShellController.columnDivider)) { minimumWidth(of: $0, sidebar: mode) }
    }

    /// Width the split columns of `layout` hold the window to: their minimum, capped so the window fits its screen
    /// beside the sidebar column (`WindowRoom.detailFloor`).
    func detailFloor(of layout: SplitLayout) -> Double {
        let minimum = minimumDetailWidth(of: layout)
        guard let visibleScreen else { return minimum }
        let sidebar = room(for: sidebar).chrome
        return WindowRoom.detailFloor(minimum: minimum, visible: visibleScreen, sidebar: sidebar)
    }

    /// Receives the combined column width from the shell host. A detail narrower than its minimum grows the window on
    /// the next main-queue turn, as far as the screen allows; a window the user resizes is left alone.
    func detailLaidOut(width: Double) {
        guard let window, !window.inLiveResize else { return }
        if width + 0.5 < detailFloor(of: layout) { scheduleRoom() }
    }

    /// Applies `change` to the layout when the window can show the resulting splits at their minimum widths, growing
    /// the window within its screen if needed. Without room on the screen, sets `commandError` to the reason and leaves
    /// layout and window unchanged.
    @discardableResult
    func changeLayoutWithRoom(_ change: (inout SplitLayout) -> Void) -> Bool {
        var changed = layout
        change(&changed)
        if let window, let growth = growth(for: changed) {
            switch growth {
            case .fits: break
            case let .grow(to): window.setFrame(to, display: true)
            case .noRoom:
                commandError = Self.noRoom
                return false
            }
        }
        layout = changed
        return true
    }

    static let noRoom = "The screen has no room for every split at its minimum width. Close a split or collapse the sidebar."

    /// True when the window has, or can grow to, the room `change` of the layout needs; changes nothing.
    private func hasRoom(for change: (inout SplitLayout) -> Void) -> Bool {
        var changed = layout
        change(&changed)
        guard let growth = growth(for: changed) else { return true }
        if case .noRoom = growth { return false }
        return true
    }

    /// How the window grows to show `layout` with every visible split at its minimum width; nil before the window
    /// exists.
    private func growth(for layout: SplitLayout, sidebar: SidebarMode? = nil) -> WindowGrowth? {
        guard let window, let visible = visibleScreen else { return nil }
        let mode = sidebar ?? self.sidebar
        let minimum = minimumDetailWidth(of: layout, sidebar: mode)
        return room(for: mode).growth(frame: window.frame, minimum: minimum, visible: visible)
    }

    func room(for mode: SidebarMode) -> WindowRoom {
        WindowRoom(sidebar: mode, sidebarWidth: SplitShellController.clamped(sidebarWidth: sidebarWidth))
    }

    /// Grows the window on the next main-queue turn so it shows the current layout with every visible split at its
    /// minimum width, at most to the width of the visible screen frame; the splits share a narrower detail below their
    /// minimums. Calls before that turn coalesce. Deferred because callers run during layout (`layout` changes from
    /// view updates, `detailLaidOut`), and a frame change inside a layout pass restarts it (Update Constraints loop).
    private func scheduleRoom() {
        guard !roomScheduled else { return }
        roomScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.roomScheduled = false
                self?.makeRoom()
            }
        }
    }

    /// Sets the sidebar mode on a user action (toggle command, split view button). Expanding first grows the window
    /// for the column, as far as the screen allows, so the column slides into room instead of squeezing the splits
    /// until the deferred growth.
    private func changeSidebar(to mode: SidebarMode) {
        if mode == .expanded, sidebar != .expanded { makeRoom(sidebar: mode) }
        sidebar = mode
    }

    private func makeRoom(sidebar: SidebarMode? = nil) {
        guard let window, let growth = growth(for: layout, sidebar: sidebar) else { return }
        switch growth {
        case .fits: break
        case let .grow(to): window.setFrame(to, display: true)
        case let .noRoom(widest):
            if widest != window.frame { window.setFrame(widest, display: true) }
        }
    }

    // MARK: Keyboard

    /// Installs the Herdr key-binding monitor for `window`. Key presses in other windows (Settings, other
    /// HerdrView windows) are left alone.
    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        visibleScreen = (window.screen ?? NSScreen.main)?.visibleFrame
        if wantsKey {
            wantsKey = false
            Self.makeKey(window)
        }
        observeWindow(window)
        moveKeyFocus()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            if event.type == .flagsChanged {
                if !event.modifierFlags.contains(.control) {
                    MainActor.assumeIsolated {
                        if self?.sessionSwitcher?.query == nil { self?.commitSessionSwitch() }
                    }
                }
                return event
            }
            // NSEvent is not Sendable.
            guard let chord = KeyChord(
                keyCode: event.keyCode, modifierFlags: UInt(event.modifierFlags.rawValue),
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) else { return event }
            let windowNumber = event.windowNumber
            let text = event.charactersIgnoringModifiers
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                self?.handle(chord, windowNumber: windowNumber, text: text, isRepeat: isRepeat) ?? false
            }
            return consumed ? nil : event
        }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            let windowNumber = event.windowNumber, location = event.locationInWindow
            let left = event.type == .leftMouseDown
            let contextClick = event.type == .rightMouseDown || (left && event.modifierFlags.contains(.control))
            MainActor.assumeIsolated {
                if contextClick { self?.sidebarPreviews.reset() }
                if self?.sessionSwitcher != nil { self?.sessionSwitcher = nil }
                self?.focusSplit(at: location, windowNumber: windowNumber)
            }
            // Default mode only: the block runs once the click finished, after the tracking loop of a text view (which
            // runs in the event tracking mode) ends. A click that leaves no selection in read-only text gives the
            // keyboard back to the key view.
            if left {
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated { self?.keyFocusAfterClick(windowNumber: windowNumber) }
                }
            }
            return event
        }
    }

    private func screenChanged() {
        let visible = (window?.screen ?? NSScreen.main)?.visibleFrame
        guard visible != visibleScreen else { return }
        visibleScreen = visible
        scheduleRoom()
    }

    func detach() {
        sessionSwitcher = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        pendingTap = nil
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        updateSeen { $0.attention(false, at: $1); return nil }
    }

    private func observeWindow(_ window: NSWindow) {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        let center = NotificationCenter.default
        let changed: @Sendable (Notification) -> Void = { [weak self] note in
            let resignedKey = note.name == NSWindow.didResignKeyNotification
                || note.name == NSApplication.didResignActiveNotification
            MainActor.assumeIsolated {
                if resignedKey {
                    self?.sessionSwitcher = nil
                    self?.dispatcher.reset()
                }
                self?.attentionChanged()
            }
        }
        windowObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] note in
                changed(note)
                MainActor.assumeIsolated { self?.moveKeyFocus() }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: changed),
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: changed),
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: changed),
            // A closing sheet hands the keyboard back to the responder it had before; a created pane takes it again.
            center.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.moveKeyFocus() }
            },
            // A smaller screen lowers the detail floor; a larger one gives room the splits may grow into.
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenChanged() }
            },
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenChanged() }
            },
        ]
        attentionChanged()
    }

    /// Records `view`, the key view of the content `content`, as the keyboard target of split `split`; the focused
    /// split takes the keyboard as `PendingKeyFocus` decides. A view of content the split no longer shows is ignored:
    /// SwiftUI updates the outgoing view once more after the incoming view registered.
    func registerKeyView(_ view: any SplitKeyView, for split: UUID, content: SplitContent) {
        guard let current = layout.splits.first(where: { $0.id == split }), content == self.content(of: current) else { return }
        keyViews[split] = WeakView(view: view, content: content)
        // SwiftUI updates a representable before inserting it into the window, and moves it to a new host on some
        // hierarchy changes (a workspace added to the sidebar), which hands the keyboard to the window.
        view.joinedWindow = { [weak self, weak view] in
            guard let self, let view, keyViews[split]?.view === view, split == layout.focused else { return }
            moveKeyFocus()
        }
        if split == layout.focused, view.window != nil { moveKeyFocus() }
    }

    /// Records `target` as the receiver of Claude Code key routes of chat split `split` while the split shows `content`;
    /// a chat the split keeps hidden does not take the routes.
    func registerChatTarget(_ target: ChatKeyTarget, for split: UUID, content: SplitContent) {
        guard let current = layout.splits.first(where: { $0.id == split }), content == self.content(of: current) else { return }
        if let entry = chatTargets[split], entry.target === target, entry.content == content { return }
        chatTargets[split] = WeakChatTarget(target: target, content: content)
        chatTargetRegistrations += 1
    }

    /// Records `view` as the column root of split `split`: the view that contains everything the split shows.
    func registerColumn(_ view: NSView, for split: UUID) {
        columns[split] = WeakColumn(view: view)
    }

    /// Chat target of the focused split while the split shows the chat the target belongs to.
    private var focusedChatTarget: ChatKeyTarget? {
        let split = layout.focusedSplit
        guard let content = content(of: split), content.chat, let entry = chatTargets[split.id], entry.content == content
        else { return nil }
        return entry.target
    }

    /// Whether split `split` has visible focus and shows `content`.
    func hasKeyboardFocus(_ split: UUID, content: SplitContent) -> Bool {
        split == layout.focused && self.content(of: layout.focusedSplit) == content
    }

    /// Key view of the focused split while the view shows the content of the split in the window.
    private var focusedKeyView: NSView? {
        let split = layout.focusedSplit
        guard let window, let content = content(of: split), let entry = keyViews[split.id], entry.content == content,
              let view = entry.view, view.window === window else { return nil }
        return view
    }

    private func keyFocusAfterClick(windowNumber: Int) {
        guard let window, window.windowNumber == windowNumber else { return }
        moveKeyFocus()
    }

    func tappedSplit(_ id: Split.ID) {
        let tap = pendingTap ?? SplitTap(layout)
        pendingTap = nil
        layout.focus(id)
        if sessions == nil || tap.interacts(with: layout.focusedSplit) {
            paneInteracted(in: id)
        }
    }

    /// Focus before the click reaches a terminal, text selection, or field that takes keyboard input.
    private func focusSplit(at location: NSPoint, windowNumber: Int) {
        guard let window, window.windowNumber == windowNumber, window.attachedSheet == nil, commandBar == nil,
              let root = window.contentView?.superview, let clicked = root.hitTest(location) else { return }
        // Hit testing, not geometry: columns extend under the toolbar, whose items belong to no split.
        let hit = layout.visibleSplits.first { split in
            guard let view = columns[split.id]?.view, view.window === window else { return false }
            return clicked.isDescendant(of: view)
        }
        pendingTap = SplitTap(layout)
        if let hit, hit.id != layout.focused { layout.focus(hit.id) }
    }

    /// Whether menu items for chat actions apply: the focused split shows a chat.
    /// Reads observed state only (layout, session snapshot), so menus refresh when it changes.
    var hasFocusedChat: Bool {
        let split = layout.focusedSplit
        return split.mode == .chat && split.pane.map(SessionNavigator(services.session.snapshot, agents: services.agentSupport).hasChat) == true
    }

    /// Agent menu state of the focused chat; nil while the focused split shows no chat.
    /// Reads observed state only (layout, session snapshot, registrations, the chat state), so menus refresh with it.
    var focusedChatMenu: AgentMenuState? {
        guard hasFocusedChat else { return nil }
        _ = chatTargetRegistrations
        return focusedChatTarget?.menu
    }

    /// Stops the running turn of the focused chat, from the agent menu.
    func interruptFocusedChat() { focusedChatTarget?.interrupt() }

    /// Compacts the context of the focused chat, from the agent menu.
    func compactFocusedChat() { focusedChatTarget?.compact() }

    /// Agent keymap of the focused chat: nil when the focused split shows no chat or the integration of the chat
    /// mirrors no agent keymap, so no agent key reaches the chat.
    var focusedAgentKeymap: AgentKeymap? {
        focusedChatTarget.flatMap { services.agentKeymap(for: $0.menu.agentKind) }
    }

    /// Runs agent action `action` from the agent menu in the focused chat, as its first routing sequence would.
    func performAgentAction(_ action: AgentKeyAction, named name: String? = nil) {
        guard let target = focusedChatTarget, target.menu.capabilities.isSuperset(of: action.requiredCapabilities)
        else { return }
        let keymap = focusedAgentKeymap
        let sequence = name.flatMap { keymap?.sequences(named: $0).first { !$0.contains { $0.modifiers.contains(.cmd) } } }
        if action.sendsPressedKeys, sequence == nil {
            commandError = "Couldn't send the action: it has no key binding in \(keymap?.configPath ?? "the agent keymap")"
            return
        }
        _ = target.perform(action, sequence ?? [], isPromptFocused)
    }

    /// Runs chat action `action` that `sequence` matched in the focused chat; whether the key press is consumed.
    /// Send now of a session without capability `sendNow` sends the send-now keys of the agent keymap to the pane, not
    /// the pressed chat sequence, which the agent terminal may bind to something else.
    func performChatKey(_ action: ChatKeyAction, sequence: [KeyChord], promptFocused: Bool) -> Bool {
        guard let target = focusedChatTarget else { return sequence.count > 1 }
        var keys = sequence
        if action == .sendNow, !target.menu.capabilities.contains(.sendNow) {
            keys = focusedAgentKeymap?.sendNowSequence ?? []
        }
        switch target.perform(AgentKeyAction(chat: action), keys, promptFocused) {
        case .handled, .startRewind: return true
        case .passOn: return sequence.count > 1
        }
    }

    /// Sends the queued prompts and the draft of the focused chat right away, from the agent menu.
    func sendNowInFocusedChat() {
        _ = performChatKey(.sendNow, sequence: [], promptFocused: isPromptFocused)
    }

    /// Runs the agent binding `name` that `sequence` matched in the focused chat; whether the key press is consumed.
    /// The routing gate: a chat whose integration has no keymap, or whose session lacks a capability the action needs
    /// (`AgentKeymap.action(named:capabilities:)`), gets nothing.
    func performAgentBinding(_ name: String, sequence: [KeyChord], promptFocused: Bool) -> Bool {
        // Earlier chords of a sequence were swallowed; a lone last chord means nothing to the focused view.
        guard let target = focusedChatTarget, let keymap = focusedAgentKeymap,
              let action = keymap.action(named: name, capabilities: target.menu.capabilities)
        else { return sequence.count > 1 }
        switch target.perform(action, sequence, promptFocused) {
        case .handled: return true
        case .passOn: return sequence.count > 1
        case .startRewind:
            let split = layout.focusedSplit
            if let pane = split.pane { dialogs.present(.rewind, pane: pane, in: split.id) }
            return true
        }
    }

    /// Chooses `option` of `setting` in the focused chat, as its menu item does.
    func chooseSettingInFocusedChat(_ setting: AgentSettingID, option: String) {
        focusedChatTarget?.chooseSetting(setting, option)
    }

    /// Presses `chord` in the key view of the focused split (the prompt in a chat), as a key press in the window would:
    /// window key bindings first, then the key view. No effect for a chord without a key event.
    func pressKeyInFocusedSplit(_ chord: KeyChord) {
        guard let window, let view = focusedKeyView, let fields = chord.keyEvent else { return }
        if window.firstResponder !== view { window.makeFirstResponder(view) }
        if handle(chord, windowNumber: window.windowNumber) { return }
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: fields.modifierFlags),
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: fields.characters, charactersIgnoringModifiers: fields.characters, isARepeat: false,
            keyCode: fields.keyCode
        )
        // An offscreen window is never key, so the event goes to the first responder directly.
        if let event { window.firstResponder?.keyDown(with: event) }
    }

    /// Opens the rewind picker of the focused chat from the agent menu.
    func rewindFocusedChat() {
        let split = layout.focusedSplit
        guard let target = focusedChatTarget, let pane = split.pane else { return }
        guard target.canRewind() else {
            commandError = "Couldn't open rewind: wait until \(target.menu.agentName) is idle and clear the prompt"
            return
        }
        if target.menu.capabilities.contains(.terminalDialogs) {
            dialogs.present(.rewind, pane: pane, in: split.id)
        } else {
            target.showRewind()
        }
    }

    /// Asks the focused chat to rewind to its last prompt, from the agent menu (capability `rewind`).
    func rewindFocusedChatToLastPrompt() { focusedChatTarget?.rewindToLastPrompt() }

    /// The focused split key view (the prompt in a chat) or a view inside it has keyboard focus.
    private var isPromptFocused: Bool {
        guard let responder = window?.firstResponder as? NSView, let view = focusedKeyView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    /// Content a split shows, as `SplitColumn` picks it: the chat of an agent pane with a chat in chat mode, otherwise the terminal.
    func content(of split: Split) -> SplitContent? {
        guard let pane = split.pane, snapshot.pane(pane) != nil else { return nil }
        return SplitContent(pane: pane, chat: split.mode == .chat && navigator.hasChat(pane))
    }

    /// Moves the keyboard as `PendingKeyFocus` decides from the current first responder: to the key view of the focused
    /// split once that view shows the focused content in the window, or away from a split without focus.
    private func moveKeyFocus() {
        // The search field of the command bar keeps the keyboard until the bar closes.
        guard commandBar == nil, focusedSearch?.isOpen != true, let window else { return }
        let target = focusedKeyView
        let current = window.firstResponder
        let move = pendingKeyFocus.move(
            shown: focusedPane, from: responderKind(current, in: window), keyViewReady: target != nil,
            sheetAttached: window.attachedSheet != nil
        )
        switch move {
        case .take:
            if let target, current !== target { window.makeFirstResponder(target) }
        case .resign:
            window.makeFirstResponder(nil)
        case .keep:
            break
        }
    }

    /// `responder` as `PendingKeyFocus` distinguishes it. A responder inside the column of another split is
    /// `.otherSplit`; otherwise any split key view counts, also one the split replaced.
    private func responderKind(_ responder: NSResponder?, in window: NSWindow) -> PendingKeyFocus.Responder {
        guard let responder, responder !== window else { return .none }
        guard let view = responder as? NSView else { return .other }
        let inOtherSplit = columns.contains { split, column in
            split != layout.focused && column.view.map { view.isDescendant(of: $0) } == true
        }
        if inOtherSplit { return .otherSplit }
        if let editor = view as? NSTextView, editor.isFieldEditor {
            return .textField
        }
        var ancestor: NSView? = view
        while let candidate = ancestor {
            if candidate is any SplitKeyView { return .keyView }
            ancestor = candidate.superview
        }
        if let text = view as? NSTextView, !text.isEditable {
            // SwiftUI updates during the selection tracking loop of the text view move the keyboard; between the mouse
            // down and the first drag the selection is still empty.
            if NSEvent.pressedMouseButtons & 1 != 0 { return .selectingText }
            return .readOnlyText(selection: text.selectedRanges.contains { $0.rangeValue.length > 0 })
        }
        return .other
    }

    func updateOpenSessions(_ open: Set<PaneID>) {
        recentPanes.retain(open)
        if let sessionSwitcher, !open.isSuperset(of: sessionSwitcher.order) { self.sessionSwitcher = nil }
    }

    func selectSwitcherSession(_ id: PaneID) {
        sessionSwitcher?.select(id)
    }

    private func cycleRecentSession(_ offset: Int, holdingControl: Bool) {
        guard sessions != nil else { return }
        if sessionSwitcher == nil {
            sessionSwitcher = SessionSwitcher(open: navigator.orderedPanes.map(\.id), recent: recentPanes.panes,
                                              current: focusedPane, offset: offset)
        } else {
            sessionSwitcher?.advance(by: offset)
        }
        if !holdingControl { commitSessionSwitch() }
    }

    private func commitSessionSwitch(to target: PaneID? = nil) {
        guard let id = target ?? sessionSwitcher?.selection else { return }
        sessionSwitcher = nil
        guard window?.isKeyWindow == true, window?.attachedSheet == nil, snapshot.pane(id) != nil,
              id != focusedPane else { return }
        pick(id)
    }

    /// Whether the key press was a Herdr, chat or agent binding and is consumed (`WindowKeyDispatcher` policy).
    /// While the command bar is open, the bar takes its keys and every other key goes to its search field and the menu.
    private func handle(_ chord: KeyChord, windowNumber: Int, text: String? = nil, isRepeat: Bool = false) -> Bool {
        guard let window, window.windowNumber == windowNumber, window.attachedSheet == nil else { return false }
        if sessionSwitcher != nil {
            if chord.modifiers == .ctrl, case let .character(key) = chord.key, let digit = key.wholeNumberValue {
                if let target = sessionSwitcher?.target(forDigit: digit) { commitSessionSwitch(to: target) }
                return true
            }
            switch chord.key {
            case .esc: sessionSwitcher = nil; return true
            case .enter: commitSessionSwitch(); return true
            case .tab where chord.modifiers.isDisjoint(with: [.cmd, .alt]):
                sessionSwitcher?.advance(by: chord.modifiers.contains(.shift) ? -1 : 1)
                return true
            case .up, .left: sessionSwitcher?.advance(by: -1); return true
            case .down, .right: sessionSwitcher?.advance(by: 1); return true
            case .backspace:
                if let query = sessionSwitcher?.query {
                    sessionSwitcher?.filter(String(query.dropLast()), in: navigator)
                }
                return true
            case .character("v") where chord.modifiers == .cmd:
                if let pasted = NSPasteboard.general.string(forType: .string)?.split(whereSeparator: { $0.isNewline }).first {
                    let query = (sessionSwitcher?.query ?? "") + pasted
                    sessionSwitcher?.filter(query, in: navigator)
                }
                return true
            case .character, .space:
                guard chord.modifiers.isDisjoint(with: [.cmd, .alt]) else { break }
                if let text, !text.isEmpty {
                    let query = (sessionSwitcher?.query ?? "") + text
                    sessionSwitcher?.filter(query, in: navigator)
                }
                return true
            default: break
            }
        }
        if let commandBar {
            if sessions != nil, services.shellBindings(prefixEnabled: false).activeAppShortcuts.contains(where: {
                $0.command == .searchMessages && $0.chord == chord
            }) {
                showMessages()
                return true
            }
            if commandBar.opensCommands(typing: text) {
                showCommands()
                return true
            }
            let path = commandBar.isWorkspacePath(in: commandBarContext)
            guard let key = CommandBarKey(chord, completingPath: path) else { return false }
            return commandBarKey(key)
        }
        // Herdr itself runs on its defaults until the config loads.
        let keymap = services.keymap ?? .herdrDefaults
        let agentKeymap = focusedAgentKeymap
        let chatKeymap = services.chatKeymap
        let prefixEnabled = UserDefaults.standard.object(forKey: PreferenceKey.herdrPrefixEnabled) as? Bool ?? true
        if dispatcherSource?.keymap != keymap || dispatcherSource?.prefixEnabled != prefixEnabled
            || dispatcherSource?.window != services.windowShortcuts
            || dispatcherSource?.chat != chatKeymap || dispatcherSource?.agent != agentKeymap {
            dispatcher = WindowKeyDispatcher(
                bindings: services.shellBindings(prefixEnabled: prefixEnabled), chat: chatKeymap,
                agent: agentKeymap?.matcher() ?? ChordSequenceMatcher([])
            )
            dispatcherSource = (keymap, prefixEnabled, services.windowShortcuts, chatKeymap, agentKeymap)
        }
        // Keys reach only the split with visible focus: a responder left in another split loses the keyboard before
        // the window delivers the key. Moving focus normally does this already; this covers responders set elsewhere.
        switch responderKind(window.firstResponder, in: window) {
        case .otherSplit:
            moveKeyFocus()
        case .readOnlyText where PendingKeyFocus.escapeLeavesReadOnlyText(chord, herdrPending: dispatcher.herdrPending):
            // Resigning clears the selection (`MarkdownNSTextView`); without a key view the window takes the keyboard.
            window.makeFirstResponder(focusedKeyView)
            return true
        case .readOnlyText where PendingKeyFocus.typingLeavesReadOnlyText(chord):
            // Typing after a click into the transcript goes to the prompt, which receives this key.
            if let view = focusedKeyView { window.makeFirstResponder(view) }
        default:
            break
        }
        // The prompt (NSTextView) keeps typing and text commands; terminals get every chord Herdr does not bind.
        let textInputFocused = window.firstResponder is NSText
        let promptFocused = isPromptFocused
        // Another text input (search field, rename dialog) keeps its keys; the transcript or no responder do not.
        let chatFocused = focusedChatTarget != nil && (promptFocused || !textInputFocused)
        let result = dispatcher.handle(chord, textInputFocused: textInputFocused, chatFocused: chatFocused, isRepeat: isRepeat)
        if case let .window(.cycleRecentSession(offset)) = result {
            cycleRecentSession(offset, holdingControl: chord.modifiers.contains(.ctrl))
            return true
        }
        if sessionSwitcher != nil { sessionSwitcher = nil }
        switch result {
        case .passOn:
            // The menu runs the first app shortcut of a command; further ones (⇧⌘\) run here.
            guard sessions == nil, let command = ShellKeyBindings.alternateAppCommand(for: chord) else { return false }
            perform(command)
            return true
        case let .window(command):
            switch command {
            case .findInChat, .findNext, .findPrevious:
                guard isEnabled(command) else { return false }
            default: break
            }
            perform(command)
            return true
        case .swallowed: return true
        case let .herdr(shortcut):
            ShellCommand(shortcut.target).map(perform)
            return true
        case let .chat(action, sequence):
            return performChatKey(action, sequence: sequence, promptFocused: promptFocused)
        case let .agent(name, sequence):
            return performAgentBinding(name, sequence: sequence, promptFocused: promptFocused)
        }
    }
}

extension HerdrTarget {
    enum Level { case workspace, tab, pane }

    static func archiveTitle(count: Int, confirm: Bool) -> String {
        let title = count > 1 ? "Archive \(count) Sessions" : "Archive Session"
        return title + (confirm ? "…" : "")
    }

    static func requiresConfirmation(_ targets: [HerdrTarget], nativeSessions: Bool, defaults: UserDefaults = .standard) -> Bool {
        guard nativeSessions, defaults.object(forKey: PreferenceKey.confirmArchive) != nil,
              !defaults.bool(forKey: PreferenceKey.confirmArchive) else { return true }
        return targets.contains { if case .workspace = $0 { true } else { false } }
    }

    /// "Panes", "Tabs" or "Workspaces" when every target is of that kind, else "Items".
    static func pluralNoun(of targets: [HerdrTarget]) -> String {
        if targets.allSatisfy({ if case .pane = $0 { true } else { false } }) { return "Panes" }
        if targets.allSatisfy({ if case .tab = $0 { true } else { false } }) { return "Tabs" }
        if targets.allSatisfy({ if case .workspace = $0 { true } else { false } }) { return "Workspaces" }
        return "Items"
    }
}

/// A reorder in the sidebar, as sent to Herdr.
enum SidebarMove: Hashable {
    case workspace(WorkspaceID, insertIndex: Int)
    case tab(TabID, insertIndex: Int)
    case swap(PaneID, PaneID)
}
