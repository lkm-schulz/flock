import HerdrKit

/// Where a pane is shown, from the point of view of one window.
public enum PanePresence: Sendable, Hashable {
    /// The focused split of this window.
    case focused
    /// A non-focused split of this window.
    case split
    /// A split of another window, none in this window.
    case otherWindow
}

/// Which panes the splits of this window and of other windows show.
public struct PaneOccupancy: Sendable, Equatable {
    private let local: Set<PaneID>
    private let focused: PaneID?
    private let remote: Set<PaneID>
    private let layout: SplitLayout

    /// `others` are the layouts of the other windows. Splits hidden by zoom still count as open.
    public init(layout: SplitLayout, others: [SplitLayout] = []) {
        local = Set(layout.splits.compactMap(\.pane))
        focused = layout.focusedSplit.pane
        remote = Set(others.flatMap { $0.splits.compactMap(\.pane) })
        self.layout = layout
    }

    /// Position of the split of this window controlling `pane` (`SplitLayout.controllingSplit(of:)`), counted from the
    /// leading edge, and the number of splits; nil when the window has one split or no split shows the pane.
    /// When several splits show the pane, the slot names the controlling one, which takes input.
    public func slot(of pane: PaneID) -> SplitSlot? {
        let splits = layout.splits
        guard splits.count > 1, let controlling = layout.controllingSplit(of: pane),
              let position = splits.firstIndex(where: { $0.id == controlling.id }) else { return nil }
        return SplitSlot(position: position, count: splits.count)
    }

    public func presence(of pane: PaneID) -> PanePresence? {
        if pane == focused { return .focused }
        if local.contains(pane) { return .split }
        return remote.contains(pane) ? .otherWindow : nil
    }
}

/// Position of the split showing a pane among all splits of a window.
public struct SplitSlot: Sendable, Hashable {
    public let position: Int
    public let count: Int

    public init(position: Int, count: Int) {
        self.position = position
        self.count = count
    }
}
