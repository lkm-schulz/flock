import Foundation
import HerdrKit

/// Index math for reordering from the sidebar: workspaces and tabs move to a Herdr insert index (`workspace.move`,
/// `tab.move`), panes swap places (`pane.swap`).
///
/// Contract:
/// - A Herdr insert index is the slot in the order before the move, 0...count (count = after the last item), the same
///   convention as the destination of SwiftUI `onMove`.
/// - Every function returns nil when the order would stay the same or an item is unknown, so callers send nothing.
public enum Reorder {
    // Boundaries are the top of each section and the bottom of the last section, in document coordinates.
    package static func workspaceSlot(at y: CGFloat, boundaries: [CGFloat]) -> Int {
        for index in boundaries.indices.dropFirst() {
            if y < (boundaries[index - 1] + boundaries[index]) / 2 { return index - 1 }
        }
        return boundaries.count - 1
    }

    /// Insert index for moving `order[source]` to the slot `destination` (SwiftUI `onMove`).
    public static func insertIndex(source: Int, destination: Int, count: Int) -> Int? {
        guard (0 ..< count).contains(source), (0 ... count).contains(destination),
              destination != source, destination != source + 1
        else { return nil }
        return destination
    }

    /// Insert index that puts `item` in the place of `target`: before `target` when `item` moves toward the front,
    /// after it when `item` moves toward the back (dropping one item onto another).
    public static func insertIndex<ID: Equatable>(moving item: ID, onto target: ID, in order: [ID]) -> Int? {
        guard let source = order.firstIndex(of: item), let place = order.firstIndex(of: target), source != place
        else { return nil }
        return place > source ? place + 1 : place
    }

    /// Insert index for moving `item` by `offset` places (negative toward the front); nil past either end.
    public static func insertIndex<ID: Equatable>(moving item: ID, by offset: Int, in order: [ID]) -> Int? {
        guard let source = order.firstIndex(of: item), order.indices.contains(source + offset) else { return nil }
        return insertIndex(moving: item, onto: order[source + offset], in: order)
    }

    /// The pane a dragged pane swaps with when SwiftUI `onMove` drops `order[source]` at the slot `destination`: the
    /// pane whose place the dragged pane lands on. Panes sit in a split tree, so a swap is the only reorder that keeps
    /// every other pane in place; for neighbours it equals the move.
    public static func swapTarget<ID>(source: Int, destination: Int, in order: [ID]) -> ID? {
        guard order.indices.contains(source) else { return nil }
        let place = destination > source ? destination - 1 : destination
        guard place != source, order.indices.contains(place) else { return nil }
        return order[place]
    }

    /// The pane `pane` swaps with to move by `offset` places in `order`; nil past either end.
    public static func swapTarget<ID: Equatable>(moving pane: ID, by offset: Int, in order: [ID]) -> ID? {
        guard offset != 0, let source = order.firstIndex(of: pane), order.indices.contains(source + offset) else { return nil }
        return order[source + offset]
    }
}

package enum SessionDrop: Equatable {
    case reorder(TabID, insertIndex: Int)
    case move(WorkspaceID, before: PaneID?)

    package init?(pane: PaneID, from workspace: WorkspaceID, to destination: WorkspaceID,
                  onto row: PaneID?, in snapshot: SessionSnapshot) {
        let target = row.flatMap(snapshot.pane)
        guard let source = snapshot.pane(pane), source.workspaceID == workspace,
              snapshot.workspace(destination) != nil,
              row == nil || target?.workspaceID == destination else { return nil }
        if workspace != destination {
            self = .move(destination, before: row)
        } else {
            let order = snapshot.tabs(in: workspace).map(\.id)
            // Dropping on a workspace header appends the session.
            guard let anchor = target?.tabID ?? order.last,
                  let index = Reorder.insertIndex(moving: source.tabID, onto: anchor, in: order) else { return nil }
            self = .reorder(source.tabID, insertIndex: index)
        }
    }
}
