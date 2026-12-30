import AgentKit
import Foundation
import HerdrKit

/// A skill of `skills/list`, invoked as `/<name>` from the chat.
struct CodexSkill: Sendable, Hashable {
    var name: String
    var description: String?
    var path: String
    /// `user`, `repo`, `system` or `admin`.
    var scope: String?
    var pluginID: String?

    var info: SlashCommandInfo {
        let source: SlashCommandSource = if let pluginID {
            .plugin(pluginID)
        } else {
            switch scope {
            case "repo": .project
            case "user": .user
            default: .builtIn
            }
        }
        return SlashCommandInfo(name: name, description: description, argumentHint: "[prompt]", source: source, supportsInline: true)
    }

    /// Enabled skills of a `skills/list` result, each name once, in result order.
    static func list(_ result: JSONValue) -> [CodexSkill] {
        var seen = Set<String>()
        var skills: [CodexSkill] = []
        for entry in result["data"]?.arrayValue ?? [] {
            for skill in entry["skills"]?.arrayValue ?? [] where skill["enabled"]?.boolValue != false {
                guard let name = skill["name"]?.stringValue, let path = skill["path"]?.stringValue,
                      seen.insert(name).inserted else { continue }
                let description = skill["interface"]?["shortDescription"]?.stringValue ?? skill["description"]?.stringValue
                skills.append(CodexSkill(
                    name: name, description: description, path: path, scope: skill["scope"]?.stringValue,
                    pluginID: skill["pluginId"]?.stringValue
                ))
            }
        }
        return skills
    }
}

/// Converts only resolved skill references between Flock slash syntax and Codex dollar syntax.
struct SkillMentions {
    let text: String
    let matches: [(offset: String.Index, name: String)]

    init(_ text: String, prefix: Character) {
        self.text = text
        matches = text.split(whereSeparator: \.isWhitespace).compactMap { word in
            guard word.first == prefix else { return nil }
            let name = word.dropFirst().prefix(while: SlashCommand.isNameCharacter)
            guard !name.isEmpty, SlashCommand.endsName(word[name.endIndex...]) else { return nil }
            return (word.startIndex, String(name))
        }
    }

    func replacingPrefix(with prefix: Character, for names: Set<String>) -> String {
        guard !names.isEmpty else { return text }
        var result = ""
        var start = text.startIndex
        for match in matches where names.contains(match.name) {
            result += text[start..<match.offset]
            result.append(prefix)
            start = text.index(after: match.offset)
        }
        result += text[start...]
        return result
    }
}

/// What the chat does for a slash command typed into a Codex chat.
enum CodexCommandRoute: Sendable, Hashable {
    /// Not a command: the text goes to the model as a prompt.
    case prompt
    /// `thread/compact/start`.
    case compact
    /// `review/start` with custom instructions.
    case review(instructions: String)
    /// `thread/name/set`.
    case rename(String)
    case goal(GoalAction)
    /// `mcpServerStatus/list`, shown as command output.
    case mcp(verbose: Bool)
    /// The question which auto-review denial may be retried (`offerDenials`).
    case approve
    /// `skills/list`, shown as command output.
    case skills
    /// `hooks/list`, shown as command output.
    case hooks
    /// Plan collaboration mode through `thread/settings/update`, then `prompt` as a turn when given.
    case plan(prompt: String?)
    /// Model and effort through `thread/settings/update`; nil keeps the current value.
    case model(String?, effort: String?)
    case fast(Bool?)
    /// A skill: a turn with the `skill` input item and the arguments as text.
    case skill(CodexSkill, prompt: String)
    /// Only the Codex TUI runs the command, or the command with these arguments.
    case unsupported

    enum GoalAction: Sendable, Hashable {
        /// `thread/goal/get`, shown as command output.
        case show
        case clear
        /// `thread/goal/set` with a status (`paused`, `active`).
        case status(String)
        /// `thread/goal/set` with an objective, status `active`.
        case set(String)
    }
}

/// Slash commands of the Codex TUI 0.177.4 (`tui/src/slash_command.rs`) and their routes in the chat
/// (docs/research/codex.md, Q7, Q11, Q12). No app-server method lists commands, so the catalog is static per version.
///
/// Contract:
/// - `builtIns` holds every command the TUI popup offers with default features on macOS, in popup order; left out:
///   commands behind features off by default (`/daybreak`, `/dot`, `/pets`, `/voice`, `/worktree`), Windows only
///   (`/setup-default-sandbox`), debug builds (`/rollout`, `/test-approval`, `/debug-*`), hidden (`/apps`), and
///   `/mention`, which only inserts `@` into the TUI composer.
/// - `route` is total: a name outside `builtIns` and `skills` routes to `.prompt`; aliases (`/clean`, `/cwd`,
///   `/remote`, `/goooal`) route like their command. A command without inline arguments in the TUI ignores its
///   arguments, as the TUI does.
/// - Built-in names win over skill names.
enum CodexCommands {
    enum Handling: Sendable, Hashable {
        /// Routed to the app-server (`route` decides per command).
        case server
        /// Only the TUI implements it.
        case terminal
    }

    struct Command: Sendable, Hashable {
        var name: String
        var description: String
        var argumentHint: String?
        /// The TUI reads inline arguments (`supports_inline_args`).
        var takesArguments: Bool
        var handling: Handling

        init(_ name: String, _ description: String, _ argumentHint: String?, _ takesArguments: Bool, _ handling: Handling) {
            self.name = name
            self.description = description
            self.argumentHint = argumentHint
            self.takesArguments = takesArguments
            self.handling = handling
        }

        var info: SlashCommandInfo {
            SlashCommandInfo(name: name, description: description, argumentHint: argumentHint, source: .builtIn)
        }
    }

    static let builtIns: [Command] = [
        Command("model", "Choose what model and reasoning effort to use", "[model] [--reasoning=<level>]", true, .server),
        Command("fast", "Toggle Fast Mode for faster responses with increased usage", "[on|off]", true, .server),
        Command("presets", "Run or save reusable prompts and slash commands", nil, false, .terminal),
        Command("ide", "Include current selection, open files, and other context from your IDE", nil, true, .terminal),
        Command("permissions", "Choose what Codex is allowed to do", "[profile]", true, .server),
        Command("keymap", "Remap TUI shortcuts", "[debug]", true, .terminal),
        Command("vim", "Toggle Vim mode for the composer", nil, false, .terminal),
        Command("experimental", "Toggle experimental features", nil, false, .terminal),
        Command("approve", "Approve one retry of a recent auto-review denial", nil, false, .terminal),
        Command("memories", "Configure memory use and generation", nil, false, .terminal),
        Command("skills", "Use skills to improve how Codex performs specific tasks", nil, false, .server),
        Command("import", "Import setup, this project, and recent chats from Claude Code", nil, false, .terminal),
        Command("hooks", "View and manage lifecycle hooks", nil, false, .server),
        Command("review", "Review my current changes and find issues", "[instructions]", true, .server),
        Command("rename", "Rename the current thread", "[name]", true, .server),
        Command("new", "Start a new chat during a conversation", "[name]", true, .terminal),
        Command("archive", "Archive this session", nil, false, .terminal),
        Command("delete", "Permanently delete this session", nil, false, .terminal),
        Command("resume", "Resume a saved chat", "[id or name]", true, .terminal),
        Command("fork", "Fork the current chat", "[name]", true, .terminal),
        Command("app", "Continue this session in the Desktop app", nil, false, .terminal),
        Command("init", "Create an AGENTS.md file with instructions for Codex", nil, false, .terminal),
        Command("compact", "Summarize conversation to prevent hitting the context limit", nil, false, .server),
        Command("config", "Configure Codex preferences", nil, false, .terminal),
        Command("recap", "Summarize the current conversation now", nil, false, .terminal),
        Command("plan", "Switch to Plan mode", "[prompt]", true, .server),
        Command("goal", "Set or view the goal for a long-running task", "[objective | clear | pause | resume | edit]", true, .server),
        Command("agents", "Open the agent command center", nil, false, .terminal),
        Command("side", "Start a side conversation", "[prompt]", true, .terminal),
        Command("btw", "Start a side conversation", "[prompt]", true, .terminal),
        Command("copy", "Copy the last response or part of it", nil, false, .terminal),
        Command("export", "Export the conversation as markdown", "[path]", true, .terminal),
        Command("raw", "Toggle raw scrollback mode for copy-friendly terminal selection", "[on | off]", true, .terminal),
        Command("tui", "Choose the TUI mode for the next launch", nil, false, .terminal),
        Command("diff", "Show git diff (including untracked files)", nil, false, .terminal),
        Command("status", "Show current session configuration and token usage", nil, false, .terminal),
        Command("daemon", "Manage the local background server", nil, false, .terminal),
        Command("rc", "Manage remote control for the local background server", nil, true, .terminal),
        Command("warnings", "View retained warnings and diagnostic details", nil, false, .terminal),
        Command("cd", "Change the current working directory", "[path]", true, .terminal),
        Command("pwd", "Show the current working directory", nil, true, .terminal),
        Command("usage", "View account usage or use a usage limit reset", "[daily | weekly | cumulative]", true, .terminal),
        Command("title", "Configure which items appear in the terminal title", nil, true, .terminal),
        Command("statusline", "Configure which items appear in the status line", nil, true, .terminal),
        Command("theme", "Choose a syntax highlighting theme", nil, false, .terminal),
        Command("mcp", "List MCP tools; /mcp verbose or /mcp login <name>", "[verbose | login <name>]", true, .server),
        Command("plugins", "Browse plugins", nil, false, .terminal),
        Command("logout", "Log out of Codex", nil, false, .terminal),
        Command("quit", "Exit Codex", nil, false, .terminal),
        Command("exit", "Exit Codex", nil, false, .terminal),
        Command("feedback", "Send logs to maintainers or save a ZIP", nil, false, .terminal),
        Command("ps", "List background terminals", nil, false, .terminal),
        Command("stop", "Stop all background terminals", nil, false, .terminal),
        Command("clear", "Clear the terminal and start a new chat", "[name]", true, .terminal),
        Command("subagents", "Switch between this session's subagents", nil, false, .terminal),
    ]

    private static let byName = Dictionary(uniqueKeysWithValues: builtIns.map { ($0.name, $0) })
    private static let aliases = ["clean": "stop", "cwd": "pwd", "remote": "rc"]

    /// The built-in command `name` names, aliases resolved.
    static func command(named name: String) -> Command? {
        if let command = byName[aliases[name] ?? name] { return command }
        // The TUI takes `/goal` with any number of o (`find_builtin_command`).
        if name.hasPrefix("g"), name.hasSuffix("al"), name.count > 3, name.dropFirst().dropLast(2).allSatisfy({ $0 == "o" }) {
            return byName["goal"]
        }
        return nil
    }

    /// Completion entries: the built-ins the app-server runs, then skills whose name no built-in takes.
    static func completions(skills: [CodexSkill]) -> [SlashCommandInfo] {
        let commands = builtIns.filter { $0.handling == .server }
        return commands.map(\.info) + skills.filter { command(named: $0.name) == nil }.map(\.info)
    }

    static func route(_ command: SlashCommand, skills: [CodexSkill]) -> CodexCommandRoute {
        guard let builtIn = Self.command(named: command.name) else {
            guard let skill = skills.first(where: { $0.name == command.name }) else { return .prompt }
            return .skill(skill, prompt: command.arguments)
        }
        let arguments = builtIn.takesArguments ? command.arguments : ""
        switch builtIn.handling {
        case .terminal:
            return .unsupported
        case .server:
            return serverRoute(builtIn.name, arguments: arguments)
        }
    }

    private static func serverRoute(_ name: String, arguments: String) -> CodexCommandRoute {
        switch name {
        case "compact":
            return .compact
        case "review":
            // Without arguments the TUI offers its presets (branch and commit pickers).
            return arguments.isEmpty ? .unsupported : .review(instructions: arguments)
        case "rename":
            return arguments.isEmpty ? .unsupported : .rename(arguments)
        case "goal":
            switch arguments.lowercased() {
            case "": return .goal(.show)
            case "clear": return .goal(.clear)
            case "pause": return .goal(.status("paused"))
            case "resume": return .goal(.status("active"))
            case "edit": return .unsupported
            default: return .goal(.set(arguments))
            }
        case "mcp":
            switch arguments.lowercased() {
            case "": return .mcp(verbose: false)
            case "verbose": return .mcp(verbose: true)
            // `login` runs the OAuth flow of the TUI; other arguments get its usage message.
            default: return .unsupported
            }
        case "skills":
            return .skills
        case "hooks":
            return .hooks
        case "plan":
            return .plan(prompt: arguments.isEmpty ? nil : arguments)
        case "fast":
            switch arguments.lowercased() {
            case "": return .fast(nil)
            case "on": return .fast(true)
            case "off": return .fast(false)
            default: return .unsupported
            }
        case "model":
            guard !arguments.isEmpty else { return .unsupported }
            return modelRoute(arguments) ?? .unsupported
        case "permissions":
            // Permission profiles (`permissionProfile/list`) are not the presets the chat offers.
            return .unsupported
        default:
            return .unsupported
        }
    }

    /// `/model <model> [--reasoning=<level>]` or `/model --reasoning <level>`; nil for anything else (`--speed`, extra
    /// words).
    private static func modelRoute(_ arguments: String) -> CodexCommandRoute? {
        var words = arguments.split(whereSeparator: \.isWhitespace).map(String.init)[...]
        var model: String?
        var effort: String?
        while let word = words.popFirst() {
            if word.hasPrefix("--reasoning=") {
                effort = String(word.dropFirst("--reasoning=".count))
            } else if word == "--reasoning" {
                guard let value = words.popFirst() else { return nil }
                effort = value
            } else if word.hasPrefix("-") || model != nil {
                return nil
            } else {
                model = word
            }
        }
        if effort?.isEmpty == true { return nil }
        return .model(model, effort: effort)
    }
}
