/// Keyboard selection in a short list below the prompt, like the Claude Code agent panel (`footer:up`, `footer:down`):
/// Down in an empty prompt selects the first row, Up and Down move, Up on the first row returns to the prompt. Pure.
///
/// Contract:
/// - `rows` passed to every call are the current rows, top to bottom; rows may change between calls.
/// - `selected` is nil while the prompt holds the keyboard.
/// - A selected row that is no longer listed counts as no selection: `move(by:in:)` then returns to the prompt.
public struct RowKeySelection<Row: Hashable & Sendable>: Sendable, Hashable {
    public private(set) var selected: Row?

    public init(selected: Row? = nil) {
        self.selected = selected
    }

    public var isActive: Bool { selected != nil }

    /// Selects the first row; returns false, and selects nothing, without rows.
    public mutating func enter(_ rows: [Row]) -> Bool {
        selected = rows.first
        return selected != nil
    }

    /// Moves the selection by `offset` rows: Up on the first row returns to the prompt, Down on the last row stays.
    public mutating func move(by offset: Int, in rows: [Row]) {
        guard let selected, let index = rows.firstIndex(of: selected) else {
            self.selected = nil
            return
        }
        let target = index + offset
        self.selected = target < 0 ? nil : rows[min(target, rows.count - 1)]
    }

    /// Returns to the prompt.
    public mutating func clear() {
        selected = nil
    }

    /// The selected row while `rows` lists it.
    public func selected(in rows: [Row]) -> Row? {
        selected.flatMap { rows.contains($0) ? $0 : nil }
    }
}
