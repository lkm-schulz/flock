import Foundation

/// Follows an agent terminal dialog (`AgentTerminalDialog`; Claude Code: rewind picker, `/resume` list, `/config`, the
/// `/diff` panel) in pane reads, to return a split to chat mode once the dialog closed. Pure.
///
/// Contract:
/// - `observe(dialogShows:at:)` takes whether a poll read showed the dialog and returns the phase after it.
/// - `.opening` until a read shows the dialog; no dialog in every read for longer than `openTimeout` after the first
///   read gives `.unknown` (no dialog opened, or detection failed; the caller keeps the terminal and offers a manual
///   way back).
/// - After the dialog showed, `closedReads` consecutive reads without the dialog give `.closed`.
/// - `.closed` and `.unknown` are final.
public struct DialogWatch: Sendable {
    public enum Phase: Sendable, Hashable { case opening, open, closed, unknown }

    public static let openTimeout: Duration = .seconds(3)
    /// Reads without the dialog that count as closed; one read may fall between two frames of a redraw.
    public static let closedReads = 2

    public private(set) var phase: Phase = .opening
    private var firstRead: ContinuousClock.Instant?
    private var missing = 0

    public init() {}

    public mutating func observe(dialogShows: Bool, at now: ContinuousClock.Instant = .now) -> Phase {
        let start = firstRead ?? now
        firstRead = start
        switch phase {
        case .opening:
            if dialogShows { phase = .open } else if now - start > Self.openTimeout { phase = .unknown }
        case .open:
            missing = dialogShows ? 0 : missing + 1
            if missing >= Self.closedReads { phase = .closed }
        case .closed, .unknown: break
        }
        return phase
    }
}
