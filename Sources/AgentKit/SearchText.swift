extension ConversationItem {
    package var searchText: String? {
        switch content {
        case .userPrompt(let prompt): prompt.text
        case .assistantText(let text), .plan(let text): text
        default: nil
        }
    }
}
