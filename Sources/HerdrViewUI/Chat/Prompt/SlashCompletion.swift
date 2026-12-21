import AgentKit
import Foundation

/// Slash command completion for the prompt bar over the commands of a session (`AgentSession.commands`).
enum SlashCompletion {
    /// The command name being typed, when the draft is a slash command without arguments yet: `"/com"` gives `"com"`.
    static func query(in draft: String) -> String? {
        guard draft.first == "/" else { return nil }
        let name = draft.dropFirst()
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == ":" || $0 == "_" }) else { return nil }
        return String(name)
    }

    /// Commands matching `query`, case-insensitive: name prefix matches first, then names whose part after a `:`
    /// namespace starts with the query, then other name or description matches. Catalog order holds within each group.
    static func matches(_ query: String, in commands: [SlashCommandInfo]) -> [SlashCommandInfo] {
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

    /// Draft text after choosing `command`.
    static func completion(_ command: SlashCommandInfo) -> String { "/\(command.name) " }
}
