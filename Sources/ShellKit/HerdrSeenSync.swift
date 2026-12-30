import Foundation
import HerdrKit

/// When a pane the user saw in the app is marked seen in Herdr (`HerdrCommands.markSeen`), which turns done into idle.
///
/// `SeenDwell` decides when the user saw a pane; `paneToMarkSeen` decides whether the mark goes out. Only a done pane
/// gets one: the mark changes nothing else, and on Herdr without `pane.mark_seen` it falls back to a focus that moves
/// every attached Herdr client.
public enum HerdrSeenSync {
    /// Pane to mark seen after the user saw `pane`; nil when nothing is sent: marking disabled, no pane, pane missing
    /// from `snapshot`, or pane not done.
    public static func paneToMarkSeen(_ pane: PaneID?, in snapshot: SessionSnapshot, enabled: Bool) -> PaneID? {
        guard enabled, let pane, snapshot.pane(pane)?.agentStatus == .done else { return nil }
        return pane
    }
}

/// When the pane of the focused split of one window counts as seen by the user.
///
/// A pane counts as seen once the split showed the pane for `dwell` seconds without a break while the window was
/// attended (key window of the active app), or at once when the user interacted with the pane (typing, sending,
/// clicking). An agent finishing in the shown pane starts the dwell again, so a finish the user watched is seen too.
/// Switching to another pane before that cancels the pending dwell, so a quick pass through the sidebar
/// marks nothing. A pane the app picked (restored layout, automatic first pane) gets no dwell; an interaction still
/// counts. Times are seconds on one monotonic clock, supplied by the caller.
public struct SeenDwell: Equatable, Sendable {
    public static let defaultDwell: TimeInterval = 5

    public private(set) var dwell: TimeInterval
    /// Pane of the focused split; nil for an empty split.
    public private(set) var pane: PaneID?
    /// Time the dwell on `pane` completes; nil while no dwell runs: no pane, window not attended, pane picked by the
    /// app, or pane already seen during this showing.
    public private(set) var deadline: TimeInterval?
    private var isAttended = false
    private var openedByUser = false
    private enum Visit: Sendable { case pending, seen, manuallyUnread }
    private var visit = Visit.pending

    public init(dwell: TimeInterval = defaultDwell) {
        self.dwell = dwell
    }

    public mutating func setDelay(_ seconds: TimeInterval, at now: TimeInterval) {
        guard seconds != dwell else { return }
        dwell = seconds
        restartDwell(at: now)
    }

    /// A manual unread mark survives the current visit, including window activation and clicks.
    public mutating func markedUnread(_ pane: PaneID) {
        guard pane == self.pane else { return }
        visit = .manuallyUnread
        deadline = nil
    }

    /// The focused split shows `pane` from `now` on; `openedByUser` is false when the app picked the pane.
    /// Explicitly opening a restored pane starts its first dwell without resetting an ongoing dwell.
    public mutating func show(_ pane: PaneID?, openedByUser: Bool, at now: TimeInterval) {
        guard pane != self.pane || (openedByUser && !self.openedByUser) else { return }
        self.pane = pane
        self.openedByUser = openedByUser
        visit = .pending
        restartDwell(at: now)
    }

    /// The window became attended or stopped being attended. Losing attention discards the elapsed dwell time.
    public mutating func attention(_ attended: Bool, at now: TimeInterval) {
        guard attended != isAttended else { return }
        isAttended = attended
        restartDwell(at: now)
    }

    /// The user typed, sent or clicked in `pane`. Returns the pane to mark seen: `pane` when the focused split shows
    /// `pane`, unless manually marked unread during the current visit, else nil.
    public mutating func interacted(with pane: PaneID) -> PaneID? {
        guard let shown = self.pane, shown == pane, visit != .manuallyUnread else { return nil }
        visit = .seen
        deadline = nil
        return shown
    }

    /// The agent of `pane` finished (became done). When the focused split shows `pane`, the pane needs another dwell,
    /// also after it counted as seen during this showing.
    public mutating func finished(_ pane: PaneID, at now: TimeInterval) {
        guard pane == self.pane else { return }
        visit = .pending
        restartDwell(at: now)
    }

    /// Returns the pane to mark seen when the dwell completed at or before `now`, once per showing.
    public mutating func advance(to now: TimeInterval) -> PaneID? {
        guard let deadline, now >= deadline, let pane else { return nil }
        visit = .seen
        self.deadline = nil
        return pane
    }

    private mutating func restartDwell(at now: TimeInterval) {
        deadline = pane != nil && openedByUser && isAttended && visit == .pending ? now + dwell : nil
    }
}
