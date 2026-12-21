import Foundation
import HerdrKit

/// One screen update of a Herdr pane terminal.
public struct TerminalFrame: Sendable, Hashable {
    /// Increases by one per frame of a feed; a gap means frames were dropped and the next `full` frame resyncs.
    public var sequence: UInt64
    public var columns: Int
    public var rows: Int
    /// True when `bytes` repaint the whole screen (first frame, after a gap or resize); false for an incremental update.
    public var isFull: Bool
    /// VT/ANSI output to feed into a terminal emulator.
    public var bytes: Data

    public init(sequence: UInt64, columns: Int, rows: Int, isFull: Bool, bytes: Data) {
        self.sequence = sequence
        self.columns = columns
        self.rows = rows
        self.isFull = isFull
        self.bytes = bytes
    }
}

/// Size of a terminal grid in cells.
public struct TerminalSize: Sendable, Hashable, CustomStringConvertible {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    public var description: String { "\(columns)x\(rows)" }
}

/// Input for a terminal.
///
/// Raw input (`bytes`, `text`) reaches the pane unchanged. Pointer input (`scroll`, `mouse`) is encoded by the feed
/// owner according to the terminal modes of the pane app, which only the owner knows.
public enum TerminalInput: Sendable, Hashable {
    /// Raw bytes as a terminal emulator encodes key presses.
    case bytes(Data)
    /// Text typed literally.
    case text(String)
    /// `lines` wheel steps (greater than 0) with the pointer over `cell`. Each step becomes one wheel report when the
    /// pane app tracks the mouse, one cursor key in the alternate screen, else one line of scrollback.
    case scroll(TerminalScrollDirection, lines: Int, at: TerminalCell? = nil)
    /// Mouse button or motion event; dropped unless the pane app enabled a mouse mode that reports it.
    case mouse(TerminalMouseEvent)
}

public enum TerminalScrollDirection: String, Sendable, Hashable {
    case up, down
}

/// Zero-based cell position in the pane grid, origin top left.
public struct TerminalCell: Sendable, Hashable {
    public var column: Int
    public var row: Int

    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }
}

/// Mouse event on the pane grid.
public struct TerminalMouseEvent: Sendable, Hashable {
    public enum Action: String, Sendable, Hashable {
        case down, up
        /// Motion with a button held.
        case drag
        /// Motion without a button.
        case move
    }

    public enum Button: String, Sendable, Hashable {
        case left, right, middle
    }

    public struct Modifiers: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let shift = Modifiers(rawValue: 1 << 0)
        public static let control = Modifiers(rawValue: 1 << 1)
        /// Option (Alt, Meta).
        public static let option = Modifiers(rawValue: 1 << 2)
    }

    public var action: Action
    /// Nil for `move`.
    public var button: Button?
    public var cell: TerminalCell
    public var modifiers: Modifiers

    public init(_ action: Action, button: Button?, at cell: TerminalCell, modifiers: Modifiers = []) {
        self.action = action
        self.button = button
        self.cell = cell
        self.modifiers = modifiers
    }
}

public extension TerminalSize {
    /// Cell under a point, clamped to the grid. `x` and `yFromTop` are in the coordinate space of a view that draws the
    /// grid from its top left corner with cells of `cellWidth` by `cellHeight`.
    func cell(x: Double, yFromTop: Double, cellWidth: Double, cellHeight: Double) -> TerminalCell {
        func index(_ offset: Double, _ extent: Double, _ count: Int) -> Int {
            guard extent > 0, offset.isFinite else { return 0 }
            return min(max(Int((offset / extent).rounded(.down)), 0), max(count - 1, 0))
        }
        return TerminalCell(column: index(x, cellWidth, columns), row: index(yFromTop, cellHeight, rows))
    }
}

/// Turns scroll wheel deltas into whole wheel steps, carrying fractions to the next event.
public struct ScrollAccumulator: Sendable, Hashable {
    private var remainder: Double = 0

    public init() {}

    /// `delta` is positive away from the user (scroll up). Precise deltas (trackpad) are points and step once per
    /// `lineHeight`; other deltas are lines. A change of direction drops the carried fraction. Returns nil while the
    /// steps add up to less than one line.
    public mutating func add(
        delta: Double, precise: Bool, lineHeight: Double
    ) -> (direction: TerminalScrollDirection, lines: Int)? {
        guard delta.isFinite, delta != 0 else { return nil }
        if remainder != 0, (remainder > 0) != (delta > 0) { remainder = 0 }
        remainder += precise ? delta / max(lineHeight, 1) : delta
        let lines = Int(remainder)
        guard lines != 0 else { return nil }
        remainder -= Double(lines)
        return (lines > 0 ? .up : .down, abs(lines))
    }
}

/// What a feed supports.
public struct TerminalCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// `send` is allowed (control client).
    public static let input = TerminalCapabilities(rawValue: 1 << 0)
    /// `resize` changes the pane size.
    public static let resize = TerminalCapabilities(rawValue: 1 << 1)
}

/// Failure of a terminal feed.
public enum TerminalError: Error, Sendable, Hashable, LocalizedError {
    /// The feed lacks the capability for this operation.
    case unsupported(String)
    /// The feed ended (pane closed, connection lost); `reason` names the cause.
    case closed(reason: String)
    case notImplemented(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupported(detail): "Not supported by this terminal feed: \(detail)"
        case let .closed(reason): "Terminal feed closed: \(reason)"
        case let .notImplemented(detail): "Not implemented yet: \(detail)"
        }
    }
}

/// Live terminal of one Herdr pane.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; methods may be called from any context.
/// - `frames` is single-consumer: iterate it from one task only. The first frame is `isFull`. Frames arrive in
///   `sequence` order; each frame states the grid size its bytes are rendered for. The stream finishes normally after
///   `close()` and with `TerminalError.closed` when the pane or connection goes away.
/// - Size: a control feed opened without an explicit size mirrors the pane at its current PTY size and follows size
///   changes made by other clients (the Herdr TUI) without resizing the pane itself; an observer keeps its open size. `resize` is the only operation that
///   changes the pane size; after it the feed holds that size until `restoreSize()` or `close()`, which both put back
///   `originalSize`.
/// - `send`, `resize` and `restoreSize` throw `TerminalError.unsupported` when `capabilities` lacks `.input` /
///   `.resize`, and `TerminalError.closed` after the feed ended.
/// - Lifecycle: `close()` is idempotent, restores the pane size when `resize` changed it, ends `frames` and stops
///   every helper process; dropping the last reference stops them too (without restoring the size).
public protocol TerminalFeed: AnyObject, Sendable {
    var pane: PaneID { get }
    var capabilities: TerminalCapabilities { get }
    /// Pane PTY size when the feed opened; nil when the feed was opened with an explicit size on a pane whose size is
    /// unknown.
    var originalSize: TerminalSize? { get }
    var frames: AsyncThrowingStream<TerminalFrame, Error> { get }
    func send(_ input: TerminalInput) async throws
    func resize(columns: Int, rows: Int) async throws
    func restoreSize() async throws
    func close() async
}

/// Opens terminal feeds.
///
/// Contract: `open` returns once the feed is attached; the first frame follows on `frames`. Throws `HerdrError` when
/// the pane is unknown or Herdr is unreachable. `control: false` attaches as an observer (no input, no resize).
/// `size: nil` keeps the pane at its current size. An explicit `size` resizes the pane (control) or renders at that
/// size (observer). Opening needs the measured pane size, so that `restoreSize()` and `close()` can put it back,
/// except for an observer with an explicit size, or a control feed with `allowsUnrestorableResize`, which then leaves
/// the pane at `size` after closing (`originalSize` nil). Without the measured size, `open` throws the error of the
/// size probe, or `TerminalError.unsupported` when the probe found no size.
public protocol TerminalFeedFactory: Sendable {
    func open(
        pane: PaneID, control: Bool, size: TerminalSize?, allowsUnrestorableResize: Bool
    ) async throws -> any TerminalFeed
}

public extension TerminalFeedFactory {
    func open(pane: PaneID, control: Bool, size: TerminalSize?) async throws -> any TerminalFeed {
        try await open(pane: pane, control: control, size: size, allowsUnrestorableResize: false)
    }

    func open(pane: PaneID, control: Bool) async throws -> any TerminalFeed {
        try await open(pane: pane, control: control, size: nil, allowsUnrestorableResize: false)
    }
}
