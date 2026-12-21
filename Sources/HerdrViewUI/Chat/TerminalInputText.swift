import AgentKit

/// Whether the terminal input of an agent shows text, from the result of reading its draft.
enum TerminalInputText {
    /// A nil draft (empty input) is false. A failed read counts as text: the takeover that follows reports the failure.
    static func isShown(in read: Result<TerminalDraft?, any Error>) -> Bool {
        switch read {
        case let .success(draft): draft != nil
        case .failure: true
        }
    }
}
