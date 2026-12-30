import Foundation

/// Account of an agent, shared by all sessions of the agent.
///
/// Contract:
/// - `status` is what the agent reports for the running sessions, never a guess from a failed turn: `restartRequired`
///   means that the running sessions use another account than a new process of the agent.
/// - A page address, a code, or a token is never part of the account.
public struct AgentAccount: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Not checked yet, or the check failed. Never holds a message back.
        case unknown
        case signedIn, signedOut, restartRequired
    }

    /// A sign-in or restart in progress.
    public enum Activity: String, Codable, Sendable {
        case signingIn, restarting
    }

    public var status = Status.unknown
    /// Email address or kind of credentials; nil when the agent names none.
    public var name: String?
    /// Where the credentials come from when the agent doesn't manage them, such as Amazon Bedrock. Signing out or
    /// switching the account in the agent has no effect then.
    public var provider: String?
    public var plan: String?
    public var activity: Activity?
    /// Why the last sign-in or restart failed.
    public var problem: String?
    /// Why the last check failed.
    public var checkProblem: String?
    /// Sign-ins and restarts that succeeded; grows by one each time.
    public var completed = 0
    /// Open sessions of the agent.
    public var sessions = 0
    /// Turns a restart interrupts; nil when unknown.
    public var runningTurns: Int?
    /// Sessions whose last turn failed for lack of a valid sign-in.
    public var failedSessions: Set<String> = []

    public init(status: Status = .unknown, name: String? = nil, plan: String? = nil) {
        self.status = status
        self.name = name
        self.plan = plan
    }

    /// The agent has no account, or not the current one.
    public var isBlocked: Bool { status == .signedOut || status == .restartRequired }
}

public enum AccountAction: Codable, Sendable, Equatable {
    case check
    /// The reply holds the page to open in the browser (`AccountOverview.page`).
    case signIn(method: String)
    case cancel
    case signOut
    /// Restarts the process all sessions share. Interrupts their turns.
    case restart
}

/// A message whose turn produced nothing for lack of a sign-in. It goes back into an empty prompt field, and only the
/// user sends it again.
public struct ReturnedPrompt: Codable, Sendable {
    public let session: String
    public let prompt: PromptSubmission

    public init(session: String, prompt: PromptSubmission) {
        self.session = session
        self.prompt = prompt
    }
}

/// Reply to every account request.
public struct AccountOverview: Codable, Sendable {
    /// By raw value of the agent kind.
    public var accounts: [String: AgentAccount]
    /// Listed until the client says whether the prompt field took the message.
    public var returned: [ReturnedPrompt]
    /// Page to open once, only in the reply to `AccountAction.signIn`. Never log or store: the address identifies the
    /// sign-in.
    public var page: URL?

    public init(accounts: [String: AgentAccount] = [:], returned: [ReturnedPrompt] = [], page: URL? = nil) {
        self.accounts = accounts
        self.returned = returned
        self.page = page
    }
}

/// Wording and choices of the sign-in window, taken from the command line of the agent.
public struct SignInPrompt: Sendable, Equatable {
    public struct Method: Sendable, Equatable, Identifiable {
        public let id: String
        public let title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    public let message: String
    /// The first method is the default.
    public let methods: [Method]
    /// Shown while the browser page is open.
    public let waiting: String
    /// What a switch to another account does before the user signs in; nil when the old account stays until then.
    public let switching: String?

    public init(message: String, methods: [Method], waiting: String, switching: String? = nil) {
        self.message = message
        self.methods = methods
        self.waiting = waiting
        self.switching = switching
    }
}

/// The agent takes no request until the user signs in or restarts the agent. Nothing was sent or started.
public struct SignInRequired: LocalizedError, Codable, Sendable, Equatable {
    public let kind: AgentKind
    public let agent: String
    /// The user signed in outside Flock, and the running agent doesn't use that sign-in yet.
    public let restart: Bool

    public init(kind: AgentKind, agent: String, restart: Bool) {
        self.kind = kind
        self.agent = agent
        self.restart = restart
    }

    public var errorDescription: String? {
        restart ? "\(agent) must restart to use the new sign-in. Open Settings › \(agent) › Account in Flock."
            : "\(agent) is signed out. Sign in under Settings › \(agent) › Account in Flock."
    }
}

/// Runs a step once after a sign-in, and never after the user declined the sign-in.
public struct HeldAction<Action> {
    private var action: Action?

    public init(_ action: Action? = nil) { self.action = action }

    /// The step, for the first caller only.
    public mutating func take() -> Action? {
        defer { action = nil }
        return action
    }

    public mutating func discard() { action = nil }
}
