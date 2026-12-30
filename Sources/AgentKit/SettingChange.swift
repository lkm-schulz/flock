import Foundation

/// A change of a session setting while the conversation runs, shown as a line of the transcript. Kept outside
/// `Conversation.items`: agents record no such item, and an extra item would end the running turn.
public struct SettingChange: Identifiable, Sendable, Hashable, Codable {
    public struct Value: Sendable, Hashable, Codable {
        /// `AgentSetting.current`.
        public var id: String
        /// `AgentSetting.displayValue` while the value was current.
        public var label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public var id: String
    public var setting: AgentSettingID
    /// `AgentSetting.label`, e.g. `Effort`.
    public var label: String
    public var from: Value
    public var to: Value
    /// Transcript text.
    public var text: String { "\(label) changed from \(from.label) to \(to.label)" }
    public var timestamp: Date
    /// Last committed conversation item at the time of the change.
    public var afterItemID: String
    /// User prompts in the conversation at the time of the change: the position when a restored history has neither the
    /// item id nor timestamps.
    public var promptCount: Int
    /// The agent was working, so the change belongs after the turn.
    public var duringTurn: Bool

    public init(
        id: String = UUID().uuidString, setting: AgentSettingID, label: String, from: Value, to: Value,
        timestamp: Date = Date(), afterItemID: String, promptCount: Int, duringTurn: Bool = false
    ) {
        self.id = id
        self.setting = setting
        self.label = label
        self.from = from
        self.to = to
        self.timestamp = timestamp
        self.afterItemID = afterItemID
        self.promptCount = promptCount
        self.duringTurn = duringTurn
    }
}

extension [SettingChange] {
    /// Adds `change`, merged with an earlier change of the setting after the same item.
    public mutating func record(_ change: SettingChange) {
        if last(where: { $0.setting == change.setting })?.afterItemID == change.afterItemID {
            merge(change)
        } else {
            append(change)
        }
    }

    /// Replaces the last change of the setting with one from its first value to the value of `change`; no change is left
    /// when both are equal.
    mutating func merge(_ change: SettingChange) {
        var change = change
        if let index = lastIndex(where: { $0.setting == change.setting }) { change.from = remove(at: index).from }
        if change.from.id != change.to.id { append(change) }
    }
}
