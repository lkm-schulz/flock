import Foundation
import HerdrKit

/// Only the committed selection changes recency. Search uses the frozen order to break ties.
package struct SessionSwitcher: Equatable {
    package static let maxRows = 9
    package var rowLimit = Self.maxRows
    package let order: [PaneID]
    package private(set) var matches: [PaneID]
    package private(set) var index: Int
    package var selection: PaneID? { matches.indices.contains(index) ? matches[index] : nil }
    // An empty search stays open after deleting the last character or releasing Control.
    package private(set) var query: String?
    private var unfilteredIndex = 0

    package init?(open: [PaneID], recent: [PaneID], current: PaneID?, offset: Int) {
        var remaining = Set(open)
        let first = current.flatMap { remaining.remove($0) }
        guard !remaining.isEmpty else { return nil }
        let visited = recent.compactMap { remaining.remove($0) }
        order = [first].compactMap { $0 } + visited + open.filter(remaining.contains)
        matches = order
        index = first == nil && offset > 0 ? 0 : (offset + order.count) % order.count
    }

    package mutating func filter(_ text: String, in navigator: SessionNavigator) {
        if query == nil { unfilteredIndex = index }
        query = text
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            matches = order
            index = unfilteredIndex
            return
        }
        let panes = Dictionary(navigator.snapshot.panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        matches = CommandBar.ranked(order.compactMap { panes[$0] }, query: trimmed, in: navigator)
        index = 0
    }

    package mutating func advance(by offset: Int) {
        guard !matches.isEmpty else { return }
        index = (index + matches.count + offset) % matches.count
    }

    private var numbered: ArraySlice<PaneID> { matches.prefix(9) }

    package func digit(for id: PaneID) -> Int? {
        numbered.firstIndex(of: id).map { $0 + 1 }
    }

    package func target(forDigit digit: Int) -> PaneID? {
        guard digit > 0, digit <= numbered.count else { return nil }
        return numbered[digit - 1]
    }

    package var visible: ArraySlice<PaneID> {
        let count = min(matches.count, Self.maxRows, max(1, rowLimit))
        let start = min(max(0, index - count / 2), matches.count - count)
        return matches[start ..< start + count]
    }
}
