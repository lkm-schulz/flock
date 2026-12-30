import HerdrKit

package enum SidebarItem: Hashable {
    case pane(PaneID)
    case draft(WorkspaceID)
}

/// Selection of sidebar pane rows.
///
/// Contract:
/// - One selected pane is the pane of the focused split; this type does not store it. Selecting one pane hands it to
///   the caller to show.
/// - Several selected panes (⌘-click, ⇧-click) form a set of their own; the splits keep showing what they show.
/// - `shown(focused:)` is what the list displays as selected.
public struct SidebarSelection: Sendable, Hashable {
    /// Selected panes while more than one is selected; empty otherwise.
    public private(set) var panes: Set<PaneID> = []

    public init() {}

    public var isMultiple: Bool { !panes.isEmpty }

    package func items(focused: PaneID?, draft: WorkspaceID?) -> Set<SidebarItem> {
        if !isMultiple, let draft { return [.draft(draft)] }
        return Set(shown(focused: focused).map(SidebarItem.pane))
    }

    // A range can cross drafts, but bulk commands apply only to panes.
    package mutating func selectItems(_ items: Set<SidebarItem>) -> SidebarItem? {
        if items.count == 1, case let .draft(workspace) = items.first {
            clear()
            return .draft(workspace)
        }
        let ids = items.compactMap { item -> PaneID? in
            guard case let .pane(id) = item else { return nil }
            return id
        }
        return select(Set(ids)).map(SidebarItem.pane)
    }

    public func shown(focused: PaneID?) -> Set<PaneID> {
        isMultiple ? panes : Set([focused].compactMap(\.self))
    }

    /// Applies a selection change from the list; returns the pane to show in the focused split when exactly one pane
    /// is selected. An empty selection keeps the focused pane.
    public mutating func select(_ selection: Set<PaneID>) -> PaneID? {
        guard selection.count > 1 else {
            panes = []
            return selection.first
        }
        panes = selection
        return nil
    }

    /// Panes a context menu command on `pane` acts on, in `order` (sidebar order): the whole selection when it
    /// contains `pane`, else `pane` alone.
    public func targets(clicked pane: PaneID, order: [PaneID]) -> [PaneID] {
        guard panes.contains(pane) else { return [pane] }
        return order.filter(panes.contains)
    }

    public mutating func clear() { panes = [] }
}
