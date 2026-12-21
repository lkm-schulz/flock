import Foundation

/// Whether a chat shows a starting agent or a missing session while Herdr reports an agent without a session ID. Pure.
///
/// Herdr records the session ID of a starting agent without an event, a few hundred milliseconds after it detects the
/// agent (`docs/research/herdr.md`, measured with Claude Code), so a missing ID first means the agent is starting.
///
/// Contract:
/// - `observe` takes the pane state and the current time in seconds of a monotonic clock; times never decrease.
/// - The wait starts at the first observation of an agent without a session and ends when the session appears or the
///   agent goes away; a later wait starts anew.
/// - `phase` is `.starting` for the first `timeout` seconds of a wait, then `.missing`; `.none` outside a wait.
public struct SessionWait: Sendable, Hashable {
    public enum Phase: Sendable, Hashable {
        /// The pane runs no agent or reports its session.
        case none
        case starting
        case missing
    }

    /// Seconds a starting agent may take to report its session: measured 0.3 s from detection for Claude Code on
    /// Herdr 0.9.5; the margin covers slow starts (plugins, MCP servers, a loaded machine).
    public static let timeout: TimeInterval = 10

    public private(set) var phase = Phase.none
    private var since: TimeInterval?

    public init() {}

    public mutating func observe(hasAgent: Bool, hasSession: Bool, at now: TimeInterval) {
        guard hasAgent, !hasSession else {
            since = nil
            phase = .none
            return
        }
        let start = since ?? now
        since = start
        phase = now - start < Self.timeout ? .starting : .missing
    }
}
