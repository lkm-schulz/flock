import Foundation
import HerdrKit

/// Agent kinds the app has an integration for, as the shell needs them: which panes have a chat, and how a terminal
/// title of each kind reads. ShellKit names no agent; the composition root builds this value from the agent registry.
///
/// Contract:
/// - Kinds are Herdr agent names (`Agent.agent`, `Pane.agent`), e.g. `claude`, `codex`.
/// - `displayTitle(_:kind:)` is pure and returns `title` unchanged for kinds without a title rule.
public struct AgentSupport: Sendable {
    /// Kinds with a chat view.
    public var chatKinds: Set<String>
    private let titleRule: @Sendable (_ title: String, _ kind: String) -> String

    public init(chatKinds: Set<String>, displayTitle: @escaping @Sendable (_ title: String, _ kind: String) -> String = { title, _ in title }) {
        self.chatKinds = chatKinds
        titleRule = displayTitle
    }

    /// No agent integrations: no pane has a chat, titles stay as Herdr reports them.
    public static let none = AgentSupport(chatKinds: [])

    public func hasChat(kind: String?) -> Bool { kind.map(chatKinds.contains) ?? false }

    /// `title` of a pane running `kind`, as the app shows it.
    public func displayTitle(_ title: String, kind: String?) -> String {
        guard let kind else { return title }
        return titleRule(title, kind)
    }
}
