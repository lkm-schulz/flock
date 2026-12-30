import Foundation
import HerdrKit

/// A decision the agent waits for: an approval, questions to the user, or a plan to approve.
/// Claude Code uses `can_use_tool` and `elicitation`. Codex sends approvals, questions, and MCP requests through
/// the app server. An async Codex question arrives as an agent message and allows the turn to continue.
public struct AgentRequest: Identifiable, Sendable, Hashable, Codable {
    public var id: String
    public var session: AgentSessionID
    public var created: Date
    public var kind: Kind
    /// Id of the conversation item the request belongs to (the tool waiting for approval); nil until known.
    public var itemID: String?
    /// The backend accepts only offered options or explicitly allowed free text, without dismissal.
    public var requiresExplicitAnswer = false
    /// Optional cancellation choice for forms that distinguish cancellation from declining.
    public var formCancellationID: String?
    /// The request shows everything the item `itemID` says, so the chat hides that item while the request is pending
    /// (Codex async questions: the question message is the request).
    public var showsItem: Bool
    /// False for questions the user can ignore while the agent continues the turn.
    public var blocksTurn: Bool

    public init(
        id: String, session: AgentSessionID, created: Date, kind: Kind, itemID: String? = nil,
        showsItem: Bool = false, blocksTurn: Bool = true
    ) {
        self.id = id
        self.session = session
        self.created = created
        self.kind = kind
        self.itemID = itemID
        self.showsItem = showsItem
        self.blocksTurn = blocksTurn
    }

    public enum Kind: Sendable, Hashable, Codable {
        case approval(Approval)
        case questions([Question])
        /// A plan to approve, Markdown; `options` are the modes to continue in, in menu order.
        case plan(markdown: String, options: [ApprovalOption])
    }
}

/// Request to run a tool.
public struct Approval: Sendable, Hashable, Codable {
    public enum Subject: Sendable, Hashable, Codable {
        case command(CommandRun)
        case fileChange([FileChange])
        /// Any other tool, or every tool of an agent that asks per tool (Claude Code): `name` as the agent reports it,
        /// `kind` as in the conversation (`ToolUse.kind`) for symbol and detail, `summary` one line, `input` the full
        /// tool input.
        case tool(name: String, kind: ToolKind, summary: String, input: JSONValue)
    }

    public var subject: Subject
    /// A URL to open after the user chooses the one-time approval option.
    public var destination: URL?
    /// Why the agent asks (Codex `reason`); nil when the agent gives none.
    public var reason: String?
    /// Choices in menu order, as the agent offers them; the UI shows each as a button and never adds its own.
    public var options: [ApprovalOption]

    public init(subject: Subject, reason: String? = nil, options: [ApprovalOption]) {
        self.subject = subject
        self.reason = reason
        self.options = options
    }
}

/// One choice of an approval or plan request.
public struct ApprovalOption: Identifiable, Sendable, Hashable, Codable {
    public enum Role: Sendable, Hashable, Codable {
        /// Allows this call only.
        case allowOnce
        /// Allows this call and similar later calls (for the session, or by a rule).
        case allowAlways
        /// Denies the call; the agent continues the turn.
        case deny
        /// Denies the call and stops the turn.
        case cancel
    }

    /// Opaque to the UI; passed back in `RequestResponse.choose`.
    public var id: String
    public var label: String
    public var role: Role

    public init(id: String, label: String, role: Role) {
        self.id = id
        self.label = label
        self.role = role
    }
}

/// One question of a `questions` request.
public struct Question: Identifiable, Sendable, Hashable, Codable {
    public struct Option: Sendable, Hashable, Codable {
        public var label: String
        public var description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public var id: String
    public var header: String
    public var question: String
    public var options: [Option]
    public var multiSelect: Bool
    /// Nil for ordinary questions outside a structured form.
    public var formRequired: Bool?
    /// The user may answer with free text instead of an option.
    public var allowsOther: Bool
    /// The answer is a secret; the UI masks the input.
    public var isSecret: Bool

    public init(
        id: String, header: String = "", question: String, options: [Option] = [], multiSelect: Bool = false,
        allowsOther: Bool = true, isSecret: Bool = false, formRequired: Bool? = nil
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
        self.formRequired = formRequired
        self.allowsOther = allowsOther
        self.isSecret = isSecret
    }
}

/// The app answer to an `AgentRequest`.
public enum RequestResponse: Sendable, Hashable, Codable {
    /// Chooses an `ApprovalOption` of an approval or plan request.
    case choose(optionID: String)
    /// Denies with a message the agent reads as the reason (approval or plan request); dismisses a questions request.
    case deny(message: String)
    /// Answers of a questions request: question id to chosen labels or free text.
    case answer([String: [String]])
    /// No decision: the request returns to the terminal dialog of the agent. Only with `AgentCapabilities.releaseRequest`.
    case release
}
