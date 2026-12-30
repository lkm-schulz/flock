import Foundation
import HerdrKit
import ShellKit

/// Agent state change the user hears about.
public enum AgentAlertKind: String, Sendable, Hashable, CaseIterable {
    /// The pane became `PaneActivity.done`.
    case finished
    /// The pane became `PaneActivity.waitingOnUser`: a dialog, a permission request or a question.
    case needsAttention

    /// The kind a pane entering `activity` announces; nil for every other activity.
    public init?(entering activity: PaneActivity) {
        switch activity {
        case .done: self = .finished
        case .waitingOnUser: self = .needsAttention
        case .working, .idle, .paused, .shell, .unknown: return nil
        }
    }

    var activity: PaneActivity {
        switch self {
        case .finished: .done
        case .needsAttention: .waitingOnUser
        }
    }
}

/// User settings deciding which alerts reach the user.
public struct AgentAlertPolicy: Sendable, Hashable {
    /// Alert kinds the user wants; others are dropped.
    public var kinds: Set<AgentAlertKind>
    /// Drops an alert while the pane shows in a split of the key window of the active app.
    public var onlyWhenHidden: Bool
    /// Seconds between the state change and the alert; the alert is dropped when the pane leaves the state meanwhile.
    public var delay: TimeInterval

    public init(kinds: Set<AgentAlertKind> = Set(AgentAlertKind.allCases), onlyWhenHidden: Bool = true, delay: TimeInterval = 1) {
        self.kinds = kinds
        self.onlyWhenHidden = onlyWhenHidden
        self.delay = delay
    }
}

/// One alert to deliver: the pane and what happened to it.
public struct AgentAlertEvent: Sendable, Hashable {
    public var pane: PaneID
    public var kind: AgentAlertKind

    public init(pane: PaneID, kind: AgentAlertKind) {
        self.pane = pane
        self.kind = kind
    }
}

/// Text, sound and target of one system notification.
public struct AgentAlert: Sendable, Hashable {
    public var pane: PaneID
    public var kind: AgentAlertKind
    /// Agent and status, e.g. `Claude finished`.
    public var title: String
    /// Pane title as the sidebar shows it.
    public var subtitle: String
    /// Final reply preview or workspace and tab of the pane.
    public var body: String
    /// Sound the notification plays; nil posts it silently.
    public var sound: AlertSound?

    public init(pane: PaneID, kind: AgentAlertKind, title: String, subtitle: String, body: String, sound: AlertSound? = nil) {
        self.pane = pane
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.sound = sound
    }

    /// `alerts` with `sound(kind)` on the first alert only, the rest silent: alerts falling due together would only
    /// play over each other.
    public static func sounding(_ alerts: [AgentAlert], _ sound: (AgentAlertKind) -> AlertSound?) -> [AgentAlert] {
        alerts.enumerated().map { index, alert in
            var alert = alert
            alert.sound = index == 0 ? sound(alert.kind) : nil
            return alert
        }
    }

    /// The alert for `event` with names from `snapshot` and pane titles as `agents` reads them; nil when the pane is no
    /// longer in the snapshot.
    public init?(_ event: AgentAlertEvent, in snapshot: SessionSnapshot, agents: AgentSupport) {
        guard let pane = snapshot.pane(event.pane) else { return nil }
        let agent = snapshot.agent(in: pane.id)
        let name = [agent?.displayAgent, pane.displayAgent, agent?.agent, pane.agent]
            .compactMap { $0 }.first { !$0.isEmpty }.map(\.localizedCapitalized) ?? "Agent"
        let status = switch event.kind {
        case .finished: "finished"
        case .needsAttention: "needs your input"
        }
        let place = [snapshot.workspace(pane.workspaceID)?.label, snapshot.tab(pane.tabID)?.label]
            .compactMap { $0 }.filter { !$0.isEmpty }
        self.init(
            pane: pane.id, kind: event.kind, title: "\(name) \(status)",
            subtitle: SessionNavigator.title(of: pane, agent: agent, agents: agents), body: place.joined(separator: " › ")
        )
    }
}
