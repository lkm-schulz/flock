import AgentKit
import Observation
import ShellKit

/// The activity every integration reports for its sessions (`AgentIntegration.activities()`), observable per session.
///
/// Contract:
/// - Isolation: `@MainActor`.
/// - `activity(of:)` returns the latest activity of the session from the latest `update` of its kind; nil for a nil
///   session or one its integration reports nothing for. Observation tracks only that session, so a sidebar row
///   updates when its own session changes and stays put when another one does (same pattern as `PaneAgents`).
/// - `update(_:of:)` replaces every activity of `kind` and notifies only the readers of sessions whose activity changed.
@MainActor
final class SessionActivities {
    @Observable fileprivate final class Cell {
        var activity: SessionActivity?

        init(activity: SessionActivity?) {
            self.activity = activity
        }
    }

    private var latest: [AgentKind: [AgentSessionID: SessionActivity]] = [:]
    private var cells: [AgentSessionID: Cell] = [:]

    func activity(of session: AgentSessionID?) -> SessionActivity? {
        guard let session else { return nil }
        if let cell = cells[session] { return cell.activity }
        let cell = Cell(activity: latest[session.kind]?[session])
        cells[session] = cell
        return cell.activity
    }

    func update(_ activities: [AgentSessionID: SessionActivity], of kind: AgentKind) {
        latest[kind] = activities
        for (session, cell) in cells where session.kind == kind {
            let activity = activities[session]
            if cell.activity != activity { cell.activity = activity }
        }
    }
}

extension PaneActivity.Reported {
    /// The sidebar state of a session activity: waiting before any phase, waiting for background agents as working.
    init(_ activity: SessionActivity) {
        if activity.awaitsUser {
            self = .waitingOnUser
        } else {
            self = switch activity.phase {
            case .idle: .idle
            case .working, .waitingForBackgroundAgents: .working
            }
        }
    }
}
