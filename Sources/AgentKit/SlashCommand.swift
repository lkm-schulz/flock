import Foundation

/// A slash command typed into the agent prompt, e.g. `/compact`, `/clear`, `/plan`.
public struct SlashCommand: Sendable, Hashable, Codable {
    /// Without leading slash.
    public var name: String
    public var arguments: String

    public init(_ name: String, arguments: String = "") {
        self.name = name
        self.arguments = arguments
    }

    public var text: String { arguments.isEmpty ? "/\(name)" : "/\(name) \(arguments)" }

    package static func isNameCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "-" || c == ":" || c == "_"
    }

    package static func endsName(_ suffix: Substring) -> Bool {
        if suffix.first == "/" { return false }
        if suffix.first == ".", let next = suffix.dropFirst().first, isNameCharacter(next) { return false }
        return true
    }

    /// The command `text` names: a leading slash, a name without whitespace, then optional arguments after whitespace.
    /// Nil for text without a leading slash or without a name.
    public init?(parsing text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let rest = text.dropFirst()
        let name = rest.prefix { !$0.isWhitespace && !$0.isNewline }
        guard !name.isEmpty else { return nil }
        self.init(String(name), arguments: rest.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Origin of a slash command offered by the agent.
public enum SlashCommandSource: Sendable, Hashable, Codable {
    case builtIn
    /// Commands and skills of the user (Claude Code: `~/.claude/commands`, `~/.claude/skills`).
    case user
    /// Commands and skills of the project (Claude Code: `<project>/.claude/commands`, `<project>/.claude/skills`).
    case project
    /// An enabled plugin; the value is the plugin name.
    case plugin(String)
}

/// A slash command the agent accepts in a session.
public struct SlashCommandInfo: Sendable, Hashable, Codable {
    /// Without leading slash; plugin commands are `plugin:name`, commands in subdirectories `dir:name`.
    public var name: String
    public var description: String?
    /// Placeholder for the arguments, e.g. `<model>`.
    public var argumentHint: String?
    public var source: SlashCommandSource
    /// System skills can share the built-in source with prompt-start commands.
    public var supportsInline: Bool?

    public init(name: String, description: String? = nil, argumentHint: String? = nil, source: SlashCommandSource, supportsInline: Bool? = nil) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
        self.source = source
        self.supportsInline = supportsInline
    }
}
