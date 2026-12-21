import HerdrKit

extension HookDecision {
    /// The decision lets the call or plan proceed, so Claude Code should leave its dialog.
    public var approves: Bool {
        switch self {
        case .allow, .allowApplying, .answer, .approvePlan: true
        case .deny, .release: false
        }
    }
}

/// Tells whether Claude Code acted on an approving hook reply.
///
/// Claude Code ignores a hook `allow` for actions no permission mode approves, such as the dangerous-removal safety
/// check (`rm -f *` on a target it cannot resolve statically): the hook exits, the request disappears, and the terminal
/// dialog stays open (docs/research/claude-code.md, Safety Checks Ignore Hook Approval).
/// The hook input carries no marker for these dialogs, so the check reads the Herdr agent status after the reply.
/// An honored approval moves the agent off `blocked` within about half a second; an ignored one keeps the agent
/// `blocked` until somebody answers in the terminal.
/// The first outcome other than `pending` is final.
public struct ApprovalCheck: Sendable {
    public enum Outcome: Sendable, Hashable { case pending, accepted, ignored }

    /// Time an honored approval may keep the agent `blocked`.
    public static let grace: Duration = .seconds(2)

    private let sent: ContinuousClock.Instant
    private var outcome = Outcome.pending

    /// `sent` is the time the reply was written.
    public init(sent: ContinuousClock.Instant) { self.sent = sent }

    /// `otherRequests` counts hook requests of the session other than the answered one; the answered request stays
    /// listed until its hook exits.
    /// Another request means Claude Code moved past the approved dialog to the next one.
    public mutating func observe(agentStatus: AgentStatus, otherRequests: Int, at now: ContinuousClock.Instant) -> Outcome {
        guard outcome == .pending else { return outcome }
        if agentStatus != .blocked || otherRequests > 0 {
            outcome = .accepted
        } else if now - sent > Self.grace {
            outcome = .ignored
        }
        return outcome
    }
}
