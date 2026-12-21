import Foundation
import HerdrKit

/// Kind of coding agent as Herdr reports it (`Agent.agent`, `AgentSessionRef.agent`), e.g. `claude`, `codex`.
/// Open set: Herdr may report kinds no integration handles; such panes have no `AgentSession`.
public struct AgentKind: RawRepresentable, Sendable, Hashable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let claude: AgentKind = "claude"
    public static let codex: AgentKind = "codex"
    /// Antigravity CLI (`agy`).
    public static let antigravity: AgentKind = "agy"
}

/// Identity of one agent conversation: Claude Code session UUID, Codex thread id, Antigravity conversation id.
/// A pane changes session when the user clears or resumes a conversation (`/clear`, `/resume`, `/new`).
public struct AgentSessionID: Sendable, Hashable, Codable, CustomStringConvertible {
    public var kind: AgentKind
    /// Id the agent uses for the conversation; unique within `kind`.
    public var value: String

    public init(kind: AgentKind, value: String) {
        self.kind = kind
        self.value = value
    }

    /// Session of `agent` as Herdr reports it; nil when Herdr reports none or names the session by path only.
    public init?(_ agent: Agent) {
        guard let session = agent.session, let value = session.sessionID else { return nil }
        self.init(kind: AgentKind(rawValue: session.agent), value: value)
    }

    public var description: String { "\(kind.rawValue):\(value)" }
}

public extension Agent {
    /// Agent kind Herdr detected in the pane; nil for a plain terminal.
    var kind: AgentKind? { agent.map(AgentKind.init(rawValue:)) }
}
