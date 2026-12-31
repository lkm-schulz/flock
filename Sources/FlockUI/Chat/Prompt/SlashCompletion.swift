import AgentKit
import Foundation

/// Slash command completion for the prompt bar over the commands of a session (`AgentSession.commands`).
struct SlashCompletion: Equatable {
    let query: String
    let range: NSRange
    let isAtNameEnd: Bool
    private let appendSpace: Bool

    init?(in draft: String, selection: NSRange) {
        guard selection.length == 0, let caret = Range(selection, in: draft)?.lowerBound else { return nil }
        guard let slash = draft[..<caret].lastIndex(where: { !SlashCommand.isNameCharacter($0) }), draft[slash] == "/",
              slash == draft.startIndex || draft[draft.index(before: slash)].isWhitespace else { return nil }
        query = String(draft[draft.index(after: slash)..<caret])
        var end = draft[caret...].prefix(while: SlashCommand.isNameCharacter).endIndex
        isAtNameEnd = end == caret
        guard SlashCommand.endsName(draft[end...]) else { return nil }
        // Reuse a following space so the insertion point lands past the separator.
        appendSpace = end == draft.endIndex || draft[end] == " "
        if end != draft.endIndex && appendSpace { end = draft.index(after: end) }
        range = NSRange(slash..<end, in: draft)
    }

    func replacement(_ command: SlashCommandInfo) -> String {
        "/" + command.name + (appendSpace ? " " : "")
    }

    /// Commands matching `query`, case-insensitive: name prefix matches first, then names whose part after a `:`
    /// namespace starts with the query, then other name or description matches. Catalog order holds within each group.
    static func matches(_ query: String, in commands: [SlashCommandInfo], inline: Bool = false) -> [SlashCommandInfo] {
        let commands = inline ? commands.filter { $0.supportsInline ?? ($0.source != .builtIn) } : commands
        guard !query.isEmpty else { return commands }
        let query = query.lowercased()
        func rank(_ command: SlashCommandInfo) -> Int? {
            let name = command.name.lowercased()
            if name.hasPrefix(query) { return 0 }
            if let colon = name.lastIndex(of: ":"), name[name.index(after: colon)...].hasPrefix(query) { return 1 }
            if name.contains(query) || (command.description?.lowercased().contains(query) ?? false) { return 2 }
            return nil
        }
        return commands.enumerated()
            .compactMap { index, command in rank(command).map { (rank: $0, index: index, command: command) } }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.command)
    }
}
