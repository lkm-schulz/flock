import Foundation
import HerdrKit
import KeymapKit

/// One row of the command bar.
public enum CommandBarItem: Sendable, Hashable {
    case message(String)
    case allMessages
    case pane(PaneID)
    case workspace(WorkspaceID)
    /// Creates a tab in the workspace.
    case newTab(WorkspaceID)
    /// Only Herdr accepts a workspace label from the picker.
    case newWorkspace(label: String?)
    case command(PaletteCommand)
}

/// Group of rows under one heading.
public struct CommandBarSection: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Panes waiting on the user, then finished panes.
        case attention
        /// Panes recently shown in the window.
        case recent
        case panes
        case workspaces
        case messages
        case create
        /// Commands last run from the palette.
        case recentCommands
        case commands
        /// Commands that cannot run now, each with its reason.
        case unavailableCommands
    }

    public let kind: Kind
    public let items: [CommandBarItem]
}

/// Session state the command bar reads; the window model builds the context on each change.
public struct CommandBarContext: Sendable {
    public let navigator: SessionNavigator
    public let activities: [PaneID: PaneActivity]
    /// Panes recently shown in the window, most recent first (`RecentPanes`).
    public let recent: [PaneID]

    public let isFlock: Bool
    /// Commands of the window in display order, with those that cannot run now; read only in `.commands` mode.
    public let commands: [PaletteCommand]
    /// `RecentCommands`; IDs outside `commands` and commands that cannot run now are skipped.
    public let recentCommands: [String]

    public init(
        navigator: SessionNavigator, activities: [PaneID: PaneActivity], recent: [PaneID], isFlock: Bool = false,
        commands: [PaletteCommand] = [], recentCommands: [String] = []
    ) {
        self.commands = commands
        self.recentCommands = recentCommands
        self.isFlock = isFlock
        self.navigator = navigator
        self.activities = activities
        self.recent = recent
    }
}

/// Key the command bar handles before the search field.
public enum CommandBarKey: Sendable, Hashable {
    case up, down, enter, commandEnter, escape, tab, backspace, backtab, accept

    /// nil for keys the search field handles (characters, arrows left and right, chords with other modifiers).
    public init?(_ chord: KeyChord, completingPath: Bool = false) {
        switch (chord.key, chord.modifiers) {
        case (.up, []), (.character("p"), .ctrl): self = .up
        case (.down, []), (.character("n"), .ctrl): self = .down
        case (.enter, []): self = .enter
        case (.enter, .cmd): self = .commandEnter
        case (.esc, []): self = .escape
        case (.tab, []): self = .tab
        case (.tab, .shift) where completingPath: self = .backtab
        case (.right, []) where completingPath: self = .accept
        case (.backspace, []): self = .backspace
        default: return nil
        }
    }
}

/// Effect the window model applies for a chosen row.
public enum CommandBarAction: Sendable, Hashable {
    case showMessage(String, inNewSplit: Bool)
    case allMessages
    case showWorkspace(WorkspaceID, inNewSplit: Bool)
    /// Shows the pane in the target split, or in a new split right of the target split.
    case show(PaneID, inNewSplit: Bool)
    case expandWorkspace(WorkspaceID)
    /// Creates a tab in the workspace and shows the tab in the target split.
    case newTab(WorkspaceID)
    /// Creates a workspace and shows the workspace in the target split.
    case newWorkspace(label: String?)
    /// Runs the palette command with this ID.
    case run(String)
}

/// Result of a key press in the command bar.
public enum CommandBarOutcome: Sendable, Hashable {
    /// The bar consumed the key and updated the bar state.
    case handled
    /// The search field handles the key.
    case passOn
    /// The bar closes without an action.
    case dismiss
    /// The bar closes and the window model applies the action.
    case perform(CommandBarAction)
}

/// Pane picker, quick switcher and command palette of one window: query, workspace scope, sections, selection and key decisions.
///
/// Contract:
/// - Empty query, no scope: sections attention (waiting, then done; sidebar order), recent (`recentLimit` most recent,
///   without attention panes), create (new tab in `home`, new workspace). `current` appears in neither attention nor
///   recent.
/// - Search lists ranked panes, matching workspaces, and create rows. Only Herdr uses the query as a workspace label.
/// - An unscoped Flock path selects New Workspace. Tab and Shift-Tab cycle directories, → accepts the preview,
///   Esc clears the preview, and ↩ opens the workspace editor at the displayed path.
/// - Scope (A3): new tab in the scope workspace first, then the panes of that workspace filtered and ranked by the
///   query. A scope whose workspace left the session acts as no scope. Empty sections are omitted.
/// - Selection: the chosen row while the row is listed, else the first pane row for a typed query, else the first row.
///   Up and down clamp at the ends. A query or scope change resets the selection.
/// - Search keys: ↩ performs the selection; ⌘↩ shows a pane in a new split, only for `.switchFocused` on a split showing a
///   pane (else in the target split); Tab scopes to the workspace of the selection and clears the query; ⌫ in an
///   empty query removes the scope; esc dismisses.
/// - Commands mode: recent commands, then the others; a typed query ranks all of them (`PaletteCommand.rank`, ties in
///   context order). Commands that cannot run now follow in their own section; ↩ on one does nothing. ↩ runs the selection, ⌫ in an empty query returns to quick open, esc dismisses.
/// - Retarget (focus moved to another split while open): query, scope and selection stay; `current` becomes the pane
///   of the new target, `home` its workspace (unchanged for an empty split), and the purpose `.switchFocused`, so a
///   new split left behind stays.
/// Value type without side effects.
public struct CommandBar: Sendable, Hashable {
    public enum Purpose: Sendable, Hashable {
        /// The bar fills a split the window just added; dismissing closes the split.
        case fillNewSplit
        /// The bar replaces the pane of the focused split.
        case switchFocused
    }

    public enum Mode: Sendable, Hashable {
        /// Panes, workspaces and, in Flock, the first message results.
        case quickOpen
        /// Message results only.
        case messages
        case commands
    }

    public static let recentLimit = 6

    /// One opening of the bar: equal while the bar stays open, different once the bar opens again.
    public let id = UUID()

    /// Split the pick lands in.
    public private(set) var target: Split.ID
    public private(set) var purpose: Purpose
    /// Workspace of the create row "New tab in": the workspace of the pane focused before the bar opened.
    public private(set) var home: WorkspaceID?
    /// Pane the target split showed when the bar opened or was retargeted (none for `.fillNewSplit`).
    public private(set) var current: PaneID?
    public private(set) var query = ""
    public private(set) var scope: WorkspaceID?
    private var chosen: CommandBarItem?

    public init(target: Split.ID, purpose: Purpose, home: WorkspaceID?, current: PaneID?) {
        self.target = target
        self.purpose = purpose
        self.home = home
        self.current = current
    }

    package struct MessageRequest: Hashable {
        package let query: String
        package let workspace: String?
        package let limit: Int
    }

    public private(set) var mode = Mode.quickOpen
    package var messagesOnly: Bool { mode == .messages }
    package private(set) var hits: [MessageHit] = []
    package private(set) var messageError: String?
    package private(set) var searched: MessageRequest?

    package func messageRequest(in context: CommandBarContext) -> MessageRequest? {
        guard mode != .commands, context.isFlock, !trimmedQuery.isEmpty, !isWorkspacePath(in: context) else { return nil }
        return MessageRequest(query: trimmedQuery, workspace: activeScope(in: context)?.rawValue,
                              limit: messagesOnly ? Int.max : 2)
    }

    package mutating func receiveMessages(_ results: [MessageHit], for request: MessageRequest,
                                          in context: CommandBarContext, error: String? = nil) {
        guard request == messageRequest(in: context) else { return }
        // Preserve the highlighted navigation action when asynchronous results arrive.
        if !messagesOnly { chosen = selection(in: context) }
        hits = Array(results.prefix(request.limit))
        messageError = error
        searched = request
    }

    private mutating func resetMessages() {
        hits = []
        messageError = nil
        searched = nil
    }

    /// Whether typing `text` switches to commands: `>` at the start of quick open, as in VS Code.
    public func opensCommands(typing text: String?) -> Bool { text == ">" && mode == .quickOpen && query.isEmpty }

    /// Switches the mode. The query stays between quick open and messages; commands start and end with an empty one.
    public mutating func setMode(_ mode: Mode) {
        guard mode != self.mode else { return }
        if mode == .commands || self.mode == .commands {
            query = ""
            scope = nil
        }
        self.mode = mode
        matches = nil
        chosen = nil
        resetMessages()
    }

    package private(set) var matches: DirectoryMatches?
    package private(set) var wantsSuggestions = false

    package func isWorkspacePath(in context: CommandBarContext) -> Bool {
        guard mode == .quickOpen, context.isFlock, activeScope(in: context) == nil else { return false }
        return query.hasPrefix("/") || ["~", ".", ".."].contains { query == $0 || query.hasPrefix($0 + "/") }
    }

    package mutating func setSuggestions(_ paths: [String]) {
        matches = DirectoryMatches(input: query, paths: paths)
    }

    public mutating func setQuery(_ query: String) {
        // Only suggest children of a complete directory on Tab, so Return can open the directory itself.
        wantsSuggestions = !self.query.hasPrefix(query) && !query.hasSuffix("/") && query != "." && query != ".."
        matches = nil
        guard query != self.query else { return }
        if query.trimmingCharacters(in: .whitespaces) != trimmedQuery { resetMessages() }
        self.query = query
        chosen = nil
    }

    /// Scopes the bar to `workspace` (nil removes the scope) and clears the query.
    public mutating func setScope(_ workspace: WorkspaceID?) {
        resetMessages()
        scope = workspace
        query = ""
        chosen = nil
    }

    public mutating func select(_ item: CommandBarItem) { chosen = item }

    /// Whether ⌘↩ shows a pane in a new split (else in the target split).
    public var opensNewSplit: Bool { purpose == .switchFocused && current != nil }

    /// Points the bar at `split`, the newly focused split; see the retarget rule of the contract.
    public mutating func retarget(to split: Split, in context: CommandBarContext) {
        target = split.id
        purpose = .switchFocused
        current = split.pane
        if let workspace = split.launcherWorkspace ?? split.pane.flatMap(context.navigator.snapshot.pane)?.workspaceID,
           workspace != home {
            home = workspace
            matches = nil
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// The scope while its workspace exists.
    public func activeScope(in context: CommandBarContext) -> WorkspaceID? {
        scope.flatMap { context.navigator.snapshot.workspace($0)?.id }
    }

    public func sections(in context: CommandBarContext) -> [CommandBarSection] {
        let navigator = context.navigator
        let query = trimmedQuery
        if mode == .commands { return Self.commandSections(query: query, in: context) }
        var sections: [CommandBarSection]
        var messages = [CommandBarItem]()
        if let request = messageRequest(in: context) {
            if request == searched { messages = hits.map { .message($0.sessionID) } }
            if !messagesOnly { messages.append(.allMessages) }
        }
        let group = CommandBarSection(kind: .messages, items: messages)
        if messagesOnly { return messages.isEmpty ? [] : [group] }
        if isWorkspacePath(in: context) {
            return [CommandBarSection(kind: .create, items: [.newWorkspace(label: nil)])]
        }
        if let scope = activeScope(in: context) {
            let panes = navigator.orderedPanes.filter { $0.workspaceID == scope }
            sections = [
                CommandBarSection(kind: .create, items: [.newTab(scope)]),
                CommandBarSection(kind: .panes, items: Self.ranked(panes, query: query, in: navigator).map { .pane($0) }),
            ]
        } else if query.isEmpty {
            let order = navigator.orderedPanes.map(\.id).filter { $0 != current }
            let attention = order.filter { context.activities[$0] == .waitingOnUser }
                + order.filter { context.activities[$0] == .done }
            let present = Set(order)
            let recent = context.recent.filter { present.contains($0) && !attention.contains($0) }
                .prefix(Self.recentLimit)
            sections = [
                CommandBarSection(kind: .attention, items: attention.map { .pane($0) }),
                CommandBarSection(kind: .recent, items: recent.map { .pane($0) }),
                CommandBarSection(kind: .create, items: createItems(label: nil, in: context)),
            ]
        } else {
            let workspaces = navigator.snapshot.orderedWorkspaces
                .compactMap { workspace in Self.rank(workspace.label, query: query).map { (workspace.id, $0) } }
                .enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
                .map { CommandBarItem.workspace($0.element.0) }
            sections = [
                CommandBarSection(
                    kind: .panes,
                    items: Self.ranked(navigator.orderedPanes, query: query, in: navigator).map { .pane($0) }
                ),
                CommandBarSection(kind: .workspaces, items: workspaces),
                CommandBarSection(kind: .create, items: createItems(label: context.isFlock ? nil : query, in: context)),
            ]
        }
        if !messages.isEmpty {
            let index = sections.last?.kind == .create ? sections.count - 1 : sections.count
            sections.insert(group, at: index)
        }
        return sections.filter { !$0.items.isEmpty }
    }

    private static func commandSections(query: String, in context: CommandBarContext) -> [CommandBarSection] {
        let matches = query.isEmpty ? context.commands : context.commands.enumerated()
            .compactMap { offset, command in command.rank(query: query).map { (command, $0, offset) } }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
        let available = matches.filter { $0.unavailable == nil }
        let recent = query.isEmpty ? context.recentCommands.compactMap { id in available.first { $0.id == id } } : []
        let groups: [(CommandBarSection.Kind, [PaletteCommand])] = [
            (.recentCommands, recent),
            (.commands, available.filter { !recent.contains($0) }),
            (.unavailableCommands, matches.filter { $0.unavailable != nil }),
        ]
        return groups.filter { !$0.1.isEmpty }.map { CommandBarSection(kind: $0.0, items: $0.1.map { .command($0) }) }
    }

    private func createItems(label: String?, in context: CommandBarContext) -> [CommandBarItem] {
        let home = home.flatMap { context.navigator.snapshot.workspace($0)?.id }
        return (home.map { [.newTab($0)] } ?? []) + [.newWorkspace(label: label)]
    }

    public func items(in context: CommandBarContext) -> [CommandBarItem] { sections(in: context).flatMap(\.items) }

    /// Highlighted row; nil when the bar lists nothing.
    public func selection(in context: CommandBarContext) -> CommandBarItem? {
        selection(among: items(in: context))
    }

    private func selection(among items: [CommandBarItem]) -> CommandBarItem? {
        if let chosen, items.contains(chosen) { return chosen }
        // A command keeps the selection when its shortcut or availability changes, so ↩ never runs another command.
        if case let .command(command)? = chosen, let same = items.first(where: {
            if case let .command(other) = $0 { other.id == command.id } else { false }
        }) { return same }
        if !trimmedQuery.isEmpty, let pane = items.first(where: { if case .pane = $0 { true } else { false } }) {
            return pane
        }
        return items.first
    }

    public mutating func handle(_ key: CommandBarKey, in context: CommandBarContext) -> CommandBarOutcome {
        if isWorkspacePath(in: context) {
            switch key {
            case .tab, .down, .backtab, .up:
                wantsSuggestions = true
                matches?.cycle(key == .up || key == .backtab ? -1 : 1)
                return .handled
            case .escape where matches != nil:
                matches = nil
                wantsSuggestions = false
                return .handled
            case .accept:
                guard let matches else { return .passOn }
                setQuery(matches.path)
                return .handled
            default: break
            }
        }
        let items = items(in: context)
        let selection = selection(among: items)
        switch key {
        case .up, .down:
            guard let selection, let index = items.firstIndex(of: selection) else { return .handled }
            chosen = items[min(max(index + (key == .up ? -1 : 1), 0), items.count - 1)]
            return .handled
        case .enter, .commandEnter:
            guard let selection else { return .handled }
            return action(for: selection, inNewSplit: key == .commandEnter, in: context).map { .perform($0) } ?? .handled
        case .tab:
            guard let workspace = selection.flatMap({ workspace(of: $0, in: context) }) else { return .handled }
            if workspace != activeScope(in: context) { setScope(workspace) }
            return .handled
        case .backspace where mode == .commands:
            guard query.isEmpty else { return .passOn }
            setMode(.quickOpen)
            return .handled
        case .backspace:
            guard trimmedQuery.isEmpty, scope != nil else { return .passOn }
            setScope(nil)
            return .handled
        case .backtab, .accept: return .passOn
        case .escape:
            if messagesOnly {
                setMode(.quickOpen)
                return .handled
            }
            return .dismiss
        }
    }

    /// Action for a row the user clicked or confirmed; nil for a workspace that disappeared and a command that cannot run.
    public func action(for item: CommandBarItem, inNewSplit: Bool = false, in context: CommandBarContext)
        -> CommandBarAction?
    {
        let split = inNewSplit && opensNewSplit
        switch item {
        case .allMessages: return .allMessages
        case let .message(id): return .showMessage(id, inNewSplit: split)
        case let .pane(pane): return .show(pane, inNewSplit: split)
        case let .workspace(workspace):
            guard context.navigator.snapshot.workspace(workspace) != nil else { return nil }
            if let pane = context.navigator.representativePane(of: workspace, recent: context.recent) {
                return .show(pane, inNewSplit: split)
            }
            return context.isFlock ? .showWorkspace(workspace, inNewSplit: split) : .expandWorkspace(workspace)
        case let .newTab(workspace): return .newTab(workspace)
        case let .newWorkspace(label): return .newWorkspace(label: label)
        case let .command(command): return command.unavailable == nil ? .run(command.id) : nil
        }
    }

    private func workspace(of item: CommandBarItem, in context: CommandBarContext) -> WorkspaceID? {
        switch item {
        case let .pane(pane): context.navigator.snapshot.pane(pane)?.workspaceID
        case let .workspace(workspace), let .newTab(workspace): workspace
        case .newWorkspace, .allMessages, .command: nil
        case let .message(id):
            hits.first { $0.sessionID == id }.flatMap { context.navigator.snapshot.workspace(WorkspaceID(rawValue: $0.workspaceID))?.id }
        }
    }

    /// Shows `pane` for a pick: in a new split right of the target split, or in the target split. A pane another
    /// split already shows appears in the target split too, which then controls the pane (`SplitLayout.reveal`).
    public func show(_ pane: PaneID, inNewSplit: Bool, in layout: inout SplitLayout) {
        layout.focus(target)
        if inNewSplit {
            layout.addSplit(showing: pane)
        } else {
            layout.reveal(pane, target: .focusedSplit)
        }
    }

    /// Focuses the target split before a create action, so the created pane lands there.
    public func focusTarget(in layout: inout SplitLayout) { layout.focus(target) }

    /// Closes the bar without a pick: a `.fillNewSplit` bar removes its split while the split is still empty.
    public func dismiss(in layout: inout SplitLayout) {
        guard purpose == .fillNewSplit,
              let split = layout.splits.first(where: { $0.id == target }), split.pane == nil, split.launcherWorkspace == nil
        else { return }
        layout.focus(target)
        layout.closeFocused()
    }

    /// Ranks how `text` matches `query`: 0 prefix, 1 word prefix, 2 substring; nil without a match.
    /// Case and diacritics are ignored.
    public static func rank(_ text: String, query: String) -> Int? {
        guard let range = matchRange(in: text, query: query) else { return nil }
        if range.lowerBound == text.startIndex { return 0 }
        return isWordStart(range.lowerBound, in: text) ? 1 : 2
    }

    /// Best occurrence of `query` in `text` for highlighting: the prefix, else the first word prefix, else the first
    /// substring.
    public static func matchRange(in text: String, query: String) -> Range<String.Index>? {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return nil }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard let first = text.range(of: query, options: options) else { return nil }
        var search = first
        while true {
            if isWordStart(search.lowerBound, in: text) { return search }
            let next = text.index(after: search.lowerBound)
            guard let found = text.range(of: query, options: options, range: next ..< text.endIndex) else {
                return first
            }
            search = found
        }
    }

    private static func isWordStart(_ index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return true }
        let previous = text[text.index(before: index)]
        return !(previous.isLetter || previous.isNumber)
    }

    /// Rank of a pane for `query`: title prefix 0, title word prefix 1, title substring 2, tab or workspace label 3,
    /// any other field of `SessionNavigator.matches` 4; nil without a match.
    public static func rank(_ pane: Pane, query: String, in navigator: SessionNavigator) -> Int? {
        if let rank = rank(navigator.title(of: pane), query: query) { return rank }
        let snapshot = navigator.snapshot
        let labels = [snapshot.tab(pane.tabID)?.label, snapshot.workspace(pane.workspaceID)?.label]
        if labels.contains(where: { $0.flatMap { rank($0, query: query) } != nil }) { return 3 }
        return navigator.matches(pane, query: query) ? 4 : nil
    }

    /// `panes` matching `query`, best rank first, ties in the given order; every pane for an empty query.
    static func ranked(_ panes: [Pane], query: String, in navigator: SessionNavigator) -> [PaneID] {
        guard !query.isEmpty else { return panes.map(\.id) }
        return panes.enumerated()
            .compactMap { offset, pane in rank(pane, query: query, in: navigator).map { (pane.id, $0, offset) } }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
    }
}

/// Panes recently shown in a window, most recent first, without duplicates.
public struct RecentPanes: Sendable, Hashable {
    public static let limit = 20
    public private(set) var panes: [PaneID] = []

    private let capacity: Int

    public init(capacity: Int = Self.limit) { self.capacity = max(0, capacity) }

    package mutating func retain(_ open: Set<PaneID>) {
        panes.removeAll { !open.contains($0) }
    }

    public mutating func shown(_ pane: PaneID?) {
        guard let pane else { return }
        panes.removeAll { $0 == pane }
        panes.insert(pane, at: 0)
        if panes.count > capacity { panes.removeLast() }
    }
}
