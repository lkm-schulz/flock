import Foundation
import HerdrKit

/// What a split shows for a Claude agent pane.
public enum SplitMode: String, Sendable, Hashable, Codable {
    case chat, terminal
}

/// Where `SplitLayout.reveal` shows a pane that another split of the window already shows.
public enum RevealTarget: String, Sendable, Hashable, CaseIterable {
    /// The focused split shows the pane too and takes control of the pane; the other split becomes a read-only mirror.
    case focusedSplit
    /// Focus moves to the split controlling the pane; the focused split keeps its pane.
    case splitShowingPane
}

/// One column of a window: a Herdr pane (or none yet) shown as chat or terminal.
public struct Split: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    // Restore the underlying session after relaunch. Drafts live only in the current window.
    private enum CodingKeys: String, CodingKey {
        case id, savedPane = "pane", landingWorkspace, mode, weight
    }

    package var savedPane: PaneID?
    package var draftWorkspace: WorkspaceID?
    fileprivate var closeOnCancel = false
    package var launcherWorkspace: WorkspaceID? { draftWorkspace ?? landingWorkspace }
    public var pane: PaneID? {
        get { draftWorkspace == nil ? savedPane : nil }
        set { savedPane = newValue }
    }
    package var landingWorkspace: WorkspaceID?
    public var mode: SplitMode
    /// Relative width; columns share the window width in proportion to their weights.
    public var weight: Double

    public init(id: UUID = UUID(), pane: PaneID?, mode: SplitMode = .chat, weight: Double = 1) {
        self.id = id
        self.savedPane = pane
        self.mode = mode
        self.weight = weight
    }

    /// Whether the split shows the terminal of its pane: the pane exists in `snapshot`, and the split is in terminal mode
    /// or the pane runs no agent with a chat (`agents`). Otherwise the split shows a chat, or the empty state without a pane.
    public func showsTerminal(in snapshot: SessionSnapshot, agents: AgentSupport) -> Bool {
        guard let pane, snapshot.pane(pane) != nil else { return false }
        return mode == .terminal || !SessionNavigator(snapshot, agents: agents).hasChat(pane)
    }
}

/// Side-by-side split columns of one window with one focused split (Ghostty style).
///
/// Several splits may show the same pane. Exactly one of them controls the pane (`controllingSplit(of:)`): the split
/// showing the pane that had focus most recently. The controlling split takes input; the others mirror it read-only.
///
/// Invariants: `splits` is never empty; `focused` always names a member of `splits`; weights are positive;
/// `recency` holds every split ID once, the focused one first.
/// Value type without side effects; windows persist it as JSON for state restoration.
public struct SplitLayout: Sendable, Hashable, Codable {
    public private(set) var splits: [Split] {
        didSet {
            let ids = splits.map(\.id)
            guard ids != oldValue.map(\.id) else { return }
            recency = recency.filter(ids.contains) + ids.filter { !recency.contains($0) }
        }
    }
    public private(set) var focused: Split.ID {
        didSet { recency = [focused] + recency.filter { $0 != focused } }
    }
    /// Split IDs by last focus, most recent first.
    package private(set) var recency: [Split.ID]
    /// When true, only the focused split is visible.
    public private(set) var zoomed: Bool

    public init(pane: PaneID? = nil) {
        let split = Split(pane: pane)
        splits = [split]
        focused = split.id
        recency = [split.id]
        zoomed = false
    }

    /// One split per entry, left to right, with equal widths; the first split is focused. A pane listed twice keeps
    /// its first split only. An empty list gives one empty split.
    public init(columns: [(pane: PaneID, mode: SplitMode)]) {
        var seen = Set<PaneID>()
        let splits = columns.filter { seen.insert($0.pane).inserted }.map { Split(pane: $0.pane, mode: $0.mode) }
        self.splits = splits.isEmpty ? [Split(pane: nil)] : splits
        focused = self.splits[0].id
        recency = self.splits.map(\.id)
        zoomed = false
    }

    package init(restoring columns: [Split], focused id: UUID?, zoomed: Bool = false, recency: [UUID] = []) {
        splits = columns.isEmpty ? [Split(pane: nil)] : columns
        focused = columns.first { $0.id == id }?.id ?? splits[0].id
        let first = focused
        let ids = splits.map(\.id)
        self.recency = ([first] + recency.filter(ids.contains) + ids).reduce(into: []) {
            if !$0.contains($1) { $0.append($1) }
        }
        self.zoomed = zoomed && columns.count > 1
    }

    public var focusedSplit: Split { splits.first { $0.id == focused } ?? splits[0] }
    public var focusedIndex: Int { splits.firstIndex { $0.id == focused } ?? 0 }
    /// Splits currently on screen.
    public var visibleSplits: [Split] { zoomed ? [focusedSplit] : splits }
    /// The layout with every weight at 1: panes, modes, focus and zoom without column widths.
    public var arrangement: SplitLayout {
        var layout = self
        for index in layout.splits.indices { layout.splits[index].weight = 1 }
        return layout
    }

    /// The split that controls `pane`: of the splits showing `pane`, the one focused most recently. Nil when no split
    /// shows `pane`.
    public func controllingSplit(of pane: PaneID) -> Split? {
        recency.lazy.compactMap { id in splits.first { $0.id == id } }.first { $0.pane == pane }
    }

    /// True when split `id` controls its pane, or shows no pane; false for a read-only mirror of a pane another split
    /// controls.
    public func controls(_ id: Split.ID) -> Bool {
        guard let pane = splits.first(where: { $0.id == id })?.pane else { return true }
        return controllingSplit(of: pane)?.id == id
    }

    /// Shows `pane` in the focused split. When another split already shows `pane`, `target` decides: the focused split
    /// shows `pane` as well, or focus moves to the split controlling `pane`.
    public mutating func reveal(_ pane: PaneID, target: RevealTarget = .focusedSplit) {
        if target == .splitShowingPane, let existing = controllingSplit(of: pane) {
            focused = existing.id
            return
        }
        splits[focusedIndex].draftWorkspace = nil
        splits[focusedIndex].closeOnCancel = false
        splits[focusedIndex].landingWorkspace = nil
        splits[focusedIndex].pane = pane
    }

    package mutating func showLanding(_ workspace: WorkspaceID) {
        splits[focusedIndex].draftWorkspace = nil
        splits[focusedIndex].closeOnCancel = false
        splits[focusedIndex].pane = nil
        splits[focusedIndex].landingWorkspace = workspace
    }

    package mutating func showDraft(_ workspace: WorkspaceID, fillingNewSplit: Bool = false) {
        if let existing = splits.first(where: { $0.draftWorkspace == workspace }) {
            if fillingNewSplit && existing.id != focused { closeFocused() }
            focus(existing.id)
        } else {
            if focusedSplit.draftWorkspace == nil { splits[focusedIndex].closeOnCancel = fillingNewSplit }
            splits[focusedIndex].draftWorkspace = workspace
        }
    }

    package mutating func switchDraft(in split: Split.ID, to workspace: WorkspaceID) {
        focus(split)
        if let source = focusedSplit.draftWorkspace, source != workspace,
           splits.contains(where: { $0.draftWorkspace == workspace }) {
            finishDraft(source, session: nil)
        }
        showDraft(workspace)
    }

    package mutating func finishDraft(_ workspace: WorkspaceID, session: PaneID?) {
        guard let index = splits.firstIndex(where: { $0.draftWorkspace == workspace }) else { return }
        let close = splits[index].closeOnCancel && session == nil && focused == splits[index].id
        splits[index].draftWorkspace = nil
        splits[index].closeOnCancel = false
        if close { closeFocused() }
        if let session {
            splits[index].landingWorkspace = nil
            splits[index].pane = session
        }
    }

    /// Inserts a split right of the focused one, showing `pane`, and focuses it. Unzooms. Another split may already
    /// show `pane`; the new split then controls `pane`, since it has focus.
    public mutating func addSplit(showing pane: PaneID?, mode: SplitMode = .chat) {
        let split = Split(pane: pane, mode: mode, weight: focusedSplit.weight)
        splits.insert(split, at: focusedIndex + 1)
        focused = split.id
        zoomed = false
    }

    /// Removes the focused split and focuses its left neighbour (right one for the first split).
    /// Returns false, leaving the layout unchanged, when it is the last split: the caller closes the window.
    @discardableResult
    public mutating func closeFocused() -> Bool {
        guard splits.count > 1 else { return false }
        let index = focusedIndex
        splits.remove(at: index)
        focused = splits[max(0, index - 1)].id
        zoomed = false
        return true
    }

    public mutating func focus(_ id: Split.ID) {
        guard splits.contains(where: { $0.id == id }) else { return }
        focused = id
    }

    /// Moves focus by `offset` columns, wrapping around. While zoomed, the newly focused split becomes the zoomed one.
    public mutating func cycleFocus(by offset: Int) {
        let count = splits.count
        focused = splits[((focusedIndex + offset) % count + count) % count].id
    }

    public mutating func toggleZoom() {
        zoomed = splits.count > 1 && !zoomed
    }

    public mutating func setMode(_ mode: SplitMode, of id: Split.ID) {
        guard let index = splits.firstIndex(where: { $0.id == id }) else { return }
        splits[index].mode = mode
    }

    /// Takes the widths of the two columns beside divider `index` (between splits `index` and `index + 1`) after the
    /// user dragged that divider: the two splits share their weight in proportion to the widths. Every other split
    /// keeps its weight, also one the split view holds at its minimum width, so window and sidebar resizes never change
    /// weights. Ignored while zoomed (one column shows), for a divider that does not exist and for a width that is not
    /// positive.
    public mutating func dragDivider(_ index: Int, leftWidth: Double, rightWidth: Double) {
        guard !zoomed, index >= 0, index + 1 < splits.count, leftWidth > 0, rightWidth > 0 else { return }
        let pair = splits[index].weight + splits[index + 1].weight
        splits[index].weight = pair * leftWidth / (leftWidth + rightWidth)
        splits[index + 1].weight = pair - splits[index].weight
    }

    /// Flock keeps an open workspace selected after the last session closes and shows the first session when available.
    /// Otherwise, replace each closed pane with a visible neighbor from `previousOrder` (sidebar order): the next remaining
    /// pane of the same workspace, else the closest one before it in that workspace, else the next and then the
    /// previous pane of any workspace. Panes another split shows are skipped; a split without a candidate shows no
    /// pane. Splits stay either way, so the window shape survives.
    public mutating func replaceClosedPanes(
        previousOrder: [PanePlace], order: [PanePlace],
        openWorkspaces: Set<WorkspaceID> = [], collapsedWorkspaces: Set<WorkspaceID> = []
    ) {
        let remaining = Set(order.map(\.pane))
        let visible = collapsedWorkspaces.isEmpty ? remaining : Set(order.filter { !collapsedWorkspaces.contains($0.workspace) }.map(\.pane))
        for index in splits.indices {
            if let draft = splits[index].draftWorkspace, !openWorkspaces.contains(draft) {
                splits[index].draftWorkspace = nil
                splits[index].closeOnCancel = false
            }
            if let workspace = splits[index].landingWorkspace {
                if let first = order.first(where: { $0.workspace == workspace }) {
                    splits[index].pane = first.pane
                    splits[index].landingWorkspace = nil
                } else if !openWorkspaces.contains(workspace) {
                    splits[index].landingWorkspace = nil
                }
                continue
            }
            guard let pane = splits[index].savedPane, !remaining.contains(pane) else { continue }
            let shown = Set(splits.compactMap(\.pane))
            guard let position = previousOrder.firstIndex(where: { $0.pane == pane }) else {
                splits[index].pane = nil
                continue
            }
            let workspace = previousOrder[position].workspace
            if openWorkspaces.contains(workspace), !order.contains(where: { $0.workspace == workspace }) {
                splits[index].pane = nil
                splits[index].landingWorkspace = workspace
                continue
            }
            let candidate: (PanePlace) -> Bool = { visible.contains($0.pane) && !shown.contains($0.pane) }
            let sameWorkspace: (PanePlace) -> Bool = { $0.workspace == workspace && candidate($0) }
            let after = previousOrder[(position + 1)...], before = previousOrder[..<position]
            splits[index].pane = (after.first(where: sameWorkspace) ?? before.last(where: sameWorkspace)
                ?? after.first(where: candidate) ?? before.last(where: candidate))?.pane
        }
    }

    /// Visible splits that show a pane other than the one they showed in `old`: a pane change within a split. Splits
    /// absent from `old` (a new split, a replaced layout) and splits left without a pane are not listed.
    public func splitsShowingOtherPane(than old: SplitLayout) -> [Split.ID] {
        let before = Dictionary(old.splits.map { ($0.id, $0.pane) }, uniquingKeysWith: { first, _ in first })
        return visibleSplits.filter { split in
            guard let pane = split.pane, let previous = before[split.id] else { return false }
            return previous != pane
        }.map(\.id)
    }

    /// Restores a decoded layout whose invariants may not hold (hand-edited or older data).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var splits = try c.decode([Split].self, forKey: .splits).filter { $0.weight > 0 }
        if splits.isEmpty { splits = [Split(pane: nil)] }
        let focused = try c.decodeIfPresent(Split.ID.self, forKey: .focused)
        let ids = splits.map(\.id)
        let focusedID = ids.first { $0 == focused } ?? ids[0]
        let recent = (try c.decodeIfPresent([Split.ID].self, forKey: .recency) ?? []).filter(ids.contains)
        self.splits = splits
        self.focused = focusedID
        // Older data has no recency: position order after the focused split.
        recency = ([focusedID] + recent + ids).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        zoomed = try c.decodeIfPresent(Bool.self, forKey: .zoomed) ?? false
    }

    enum CodingKeys: String, CodingKey { case splits, focused, recency, zoomed }
}

/// A pane and its workspace, in sidebar order.
public struct PanePlace: Sendable, Hashable {
    public let pane: PaneID
    public let workspace: WorkspaceID

    public init(pane: PaneID, workspace: WorkspaceID) {
        self.pane = pane
        self.workspace = workspace
    }
}
