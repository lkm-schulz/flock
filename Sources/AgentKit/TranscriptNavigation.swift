import Foundation
import HerdrKit

/// Which transcript each chat of a window shows: the main conversation of its session, or the transcript of one
/// subagent. Pure value type.
///
/// Rules:
/// - A chat is one pane in one split (`Location`); each location keeps its own selection, so a split that returns to a
///   pane shows the subagent it showed before, and two windows or splits never share one.
/// - A selection belongs to the session it was made in: after the pane changed session (Claude Code `/clear`, `/resume`) the chat
///   shows the main transcript again.
/// - A selection naming a subagent the session does not list (transcript still loading) shows the main transcript
///   without being dropped, so the subagent returns once the transcript lists it.
public struct TranscriptNavigation: Sendable, Hashable {
    public struct Location: Sendable, Hashable {
        public var split: UUID
        public var pane: PaneID

        public init(split: UUID, pane: PaneID) {
            self.split = split
            self.pane = pane
        }
    }

    /// A subagent of a session, by the id of its starting tool (`Subagent.id`).
    public struct Selection: Sendable, Hashable {
        public var session: AgentSessionID
        public var subagent: String

        public init(session: AgentSessionID, subagent: String) {
            self.session = session
            self.subagent = subagent
        }

        /// The selected subagent among `subagents` of `session`; nil for another session or an unlisted subagent.
        public func resolve(session: AgentSessionID?, in subagents: [Subagent]) -> Subagent? {
            guard session == self.session else { return nil }
            return subagents.first { $0.id == subagent }
        }
    }

    private var selections: [Location: Selection] = [:]

    public init() {}

    public func selection(at location: Location) -> Selection? { selections[location] }

    /// Shows the subagent `selection` at `location`, or the main transcript for nil.
    public mutating func select(_ selection: Selection?, at location: Location) {
        selections[location] = selection
    }

    /// Drops the selections of splits not in `splits` (closed splits).
    public mutating func retain(splits: Set<UUID>) {
        selections = selections.filter { splits.contains($0.key.split) }
    }
}
