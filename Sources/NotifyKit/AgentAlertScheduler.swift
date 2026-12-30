import Foundation
import HerdrKit
import ShellKit

/// What the user sees of the session at one moment.
public struct AgentAlertInput: Sendable, Hashable {
    /// Activity of every pane, as the sidebar derives it (`PaneActivity`).
    public var activities: [PaneID: PaneActivity]
    /// Panes shown in a split of the key window while the app is active; empty while the app is inactive.
    public var watched: Set<PaneID>

    public init(activities: [PaneID: PaneActivity], watched: Set<PaneID> = []) {
        self.activities = activities
        self.watched = watched
    }

    /// Activity that counts for alerts. `resting` is the status without the upkeep an agent does on its own, nil while
    /// none runs. A session the user marked as unread has nothing new.
    public static func activity(_ activity: PaneActivity, resting: AgentStatus?, manuallyUnread: Bool) -> PaneActivity {
        let activity = resting.map(PaneActivity.init(status:)) ?? activity
        return activity == .done && manuallyUnread ? .idle : activity
    }
}

/// Decides when a pane state change becomes an alert, like Herdr toasts with `[ui.toast] delay_seconds`.
///
/// Rules:
/// - A pane entering `.done` (finished) or `.waitingOnUser` (needs attention) from another activity schedules an
///   alert `policy.delay` seconds later. The first activity seen for a pane (app start, new pane, reconnect after the
///   pane appeared) is a baseline and schedules nothing.
/// - At the deadline the alert is delivered only when the pane still has that activity, its kind is in
///   `policy.kinds`, and, with `policy.onlyWhenHidden`, the pane is not in `watched`. Otherwise it is dropped.
/// - A pane that leaves the activity, or disappears, before the deadline drops its alert; entering the activity again
///   schedules a new one. One pane has at most one pending alert, the latest.
/// - Times are seconds on any monotonic clock; `deadline` says when to call `update` next.
public struct AgentAlertScheduler: Sendable {
    private var activities: [PaneID: PaneActivity] = [:]
    private var pending: [PaneID: (kind: AgentAlertKind, due: TimeInterval)] = [:]

    public init() {}

    /// Earliest time a pending alert falls due; nil while none is pending.
    public var deadline: TimeInterval? { pending.values.map(\.due).min() }

    /// Takes the state at `now` and returns the alerts due at `now`, in pane order.
    public mutating func update(_ input: AgentAlertInput, policy: AgentAlertPolicy, at now: TimeInterval) -> [AgentAlertEvent] {
        for (pane, activity) in input.activities {
            let previous = activities[pane]
            guard previous != activity else { continue }
            if previous != nil, let kind = AgentAlertKind(entering: activity) {
                pending[pane] = (kind, now + max(policy.delay, 0))
            }
        }
        activities = input.activities
        pending = pending.filter { pane, alert in activities[pane] == alert.kind.activity }

        let due = pending.filter { $0.value.due <= now }
        for pane in due.keys { pending[pane] = nil }
        return due
            .filter { pane, alert in
                policy.kinds.contains(alert.kind) && !(policy.onlyWhenHidden && input.watched.contains(pane))
            }
            .map { AgentAlertEvent(pane: $0.key, kind: $0.value.kind) }
            .sorted { $0.pane.rawValue < $1.pane.rawValue }
    }
}
