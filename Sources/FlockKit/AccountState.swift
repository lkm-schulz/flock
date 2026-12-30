import AgentKit
import Foundation

/// What an agent reports about its account outside of any session.
enum AccountReport: Sendable, Equatable {
    /// `revision` changes with every new sign-in, where the agent reports such a value.
    case signedIn(name: String?, plan: String? = nil, revision: String? = nil)
    case signedOut
    /// A newly started process of the agent uses the account `stored`, but the shared process uses `running`, or none.
    case signedInElsewhere(running: String?, stored: String?)
    /// The credentials don't belong to the agent: a model provider such as Amazon Bedrock, or an API key from outside.
    case external(provider: String)
}

/// Derives the account status of one agent. Pure.
///
/// Rules:
/// - Only a report of the agent changes the status. A failed turn marks its session and asks for a new report.
/// - A restart that didn't change the report is not offered again.
struct AccountState {
    private(set) var report: AccountReport?
    private(set) var checked: ContinuousClock.Instant?
    /// Sessions whose last turn failed for lack of a valid sign-in.
    private(set) var failed: Set<String> = []
    /// The last failed turn ran with other credentials than a new process of the agent has.
    private(set) var outdated = false
    private var restarted = false
    /// The report a restart didn't change.
    private var settled: AccountReport?
    private var offeredRestart = false

    var status: AgentAccount.Status {
        switch report {
        case nil: .unknown
        case .signedIn, .external: .signedIn
        case .signedOut: .signedOut
        case .signedInElsewhere(let running, _):
            if settled != report { .restartRequired } else { running == nil ? .signedOut : .signedIn }
        }
    }

    /// A restart was tried and no turn has succeeded since.
    var recovering: Bool { restarted }

    var isBlocked: Bool { status == .signedOut || status == .restartRequired }

    /// Whether the agent can't take a request now. An agent with an outdated account can still answer, so the restart is
    /// offered once, and the next request goes out.
    mutating func refuses() -> Bool {
        guard status == .restartRequired, case .signedInElsewhere(.some, _) = report else { return isBlocked }
        defer { offeredRestart = true }
        return !offeredRestart
    }

    mutating func receive(_ next: AccountReport, at time: ContinuousClock.Instant = .now) {
        checked = time
        guard next != report else { return }
        offeredRestart = false
        if case .signedInElsewhere = next, restarted { settled = next } else if next != settled { settled = nil }
        switch next {
        // Another sign-in than the one that failed.
        case .signedIn where report != nil: failed = []
        case .external: failed = []
        default: break
        }
        report = next
    }

    /// False when the failure has another cause than the account of the agent.
    mutating func fail(_ failure: SignInFailure, in session: String) -> Bool {
        if case .external = report { return false }
        failed.insert(session)
        outdated = failure == .outdated && !restarted
        offeredRestart = false
        return true
    }

    /// The user sends the next message in `session`.
    mutating func retry(in session: String) { failed.remove(session) }

    /// The agent finished a turn in `session`.
    mutating func succeed(in session: String) {
        failed.remove(session)
        outdated = false
        restarted = false
    }

    /// A sign-in completed. The next report names the account.
    mutating func signIn() { self = AccountState(report: .signedIn(name: nil)) }

    mutating func restart() { self = AccountState(report: .signedIn(name: nil), restarted: true) }

    init() {}

    private init(report: AccountReport, restarted: Bool = false) {
        self.report = report
        self.restarted = restarted
    }
}
