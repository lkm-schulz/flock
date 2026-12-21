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
        return SlashCommandInfo(name: name, description: description, argumentHint: "[prompt]", source: source)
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
    /// `skills/list`, shown as command output.
    case skills
    /// `hooks/list`, shown as command output.
    case hooks
    /// Plan collaboration mode through `thread/settings/update`, then `prompt` as a turn when given.
    case plan(prompt: String?)
    /// Model and effort through `thread/settings/update`; nil keeps the current value.
    case model(String?, effort: String?)
    /// A skill: a turn with the `skill` input item and the arguments as text.
    case skill(CodexSkill, prompt: String)
    /// Typed into the TUI, which opens a view the chat cannot show: the chat shows the terminal meanwhile.
    case terminalView
    /// Typed into the TUI, which handles it without a view (or moves to another thread).
    case terminal

    enum GoalAction: Sendable, Hashable {
        /// `thread/goal/get`, shown as command output.
        case show
        case clear
        /// `thread/goal/set` with a status (`paused`, `active`).
        case status(String)
        /// `thread/goal/set` with an objective, status `active`.
        case set(String)
    }

    /// The command runs in the TUI.
    var isTerminal: Bool { self == .terminal || self == .terminalView }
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
        /// Typed into the TUI; opens a view without arguments.
        case view
        /// Typed into the TUI; no view.
        case send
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
        Command("presets", "Run or save reusable prompts and slash commands", nil, false, .view),
        Command("ide", "Include current selection, open files, and other context from your IDE", nil, true, .send),
        Command("permissions", "Choose what Codex is allowed to do", "[profile]", true, .server),
        Command("keymap", "Remap TUI shortcuts", "[debug]", true, .view),
        Command("vim", "Toggle Vim mode for the composer", nil, false, .send),
        Command("experimental", "Toggle experimental features", nil, false, .view),
        Command("approve", "Approve one retry of a recent auto-review denial", nil, false, .view),
        Command("memories", "Configure memory use and generation", nil, false, .view),
        Command("skills", "Use skills to improve how Codex performs specific tasks", nil, false, .server),
        Command("import", "Import setup, this project, and recent chats from Claude Code", nil, false, .view),
        Command("hooks", "View and manage lifecycle hooks", nil, false, .server),
        Command("review", "Review my current changes and find issues", "[instructions]", true, .server),
        Command("rename", "Rename the current thread", "[name]", true, .server),
        Command("new", "Start a new chat during a conversation", "[name]", true, .view),
        Command("archive", "Archive this session", nil, false, .view),
        Command("delete", "Permanently delete this session", nil, false, .view),
        Command("resume", "Resume a saved chat", "[id or name]", true, .view),
        Command("fork", "Fork the current chat", "[name]", true, .view),
        Command("app", "Continue this session in the Desktop app", nil, false, .send),
        Command("init", "Create an AGENTS.md file with instructions for Codex", nil, false, .send),
        Command("compact", "Summarize conversation to prevent hitting the context limit", nil, false, .server),
        Command("config", "Configure Codex preferences", nil, false, .view),
        Command("recap", "Summarize the current conversation now", nil, false, .send),
        Command("plan", "Switch to Plan mode", "[prompt]", true, .server),
        Command("goal", "Set or view the goal for a long-running task", "[objective | clear | pause | resume | edit]", true, .server),
        Command("agents", "Open the agent command center", nil, false, .view),
        Command("side", "Start a side conversation", "[prompt]", true, .view),
        Command("btw", "Start a side conversation", "[prompt]", true, .view),
        Command("copy", "Copy the last response or part of it", nil, false, .view),
        Command("export", "Export the conversation as markdown", "[path]", true, .view),
        Command("raw", "Toggle raw scrollback mode for copy-friendly terminal selection", "[on | off]", true, .send),
        Command("tui", "Choose the TUI mode for the next launch", nil, false, .view),
        Command("diff", "Show git diff (including untracked files)", nil, false, .view),
        Command("status", "Show current session configuration and token usage", nil, false, .view),
        Command("daemon", "Manage the local background server", nil, false, .view),
        Command("rc", "Manage remote control for the local background server", nil, true, .view),
        Command("warnings", "View retained warnings and diagnostic details", nil, false, .view),
        Command("cd", "Change the current working directory", "[path]", true, .send),
        Command("pwd", "Show the current working directory", nil, true, .send),
        Command("usage", "View account usage or use a usage limit reset", "[daily | weekly | cumulative]", true, .view),
        Command("title", "Configure which items appear in the terminal title", nil, true, .view),
        Command("statusline", "Configure which items appear in the status line", nil, true, .view),
        Command("theme", "Choose a syntax highlighting theme", nil, false, .view),
        Command("mcp", "List MCP tools; /mcp verbose or /mcp login <name>", "[verbose | login <name>]", true, .server),
        Command("plugins", "Browse plugins", nil, false, .send),
        Command("logout", "Log out of Codex", nil, false, .send),
        Command("quit", "Exit Codex", nil, false, .send),
        Command("exit", "Exit Codex", nil, false, .send),
        Command("feedback", "Send logs to maintainers or save a ZIP", nil, false, .view),
        Command("ps", "List background terminals", nil, false, .send),
        Command("stop", "Stop all background terminals", nil, false, .send),
        Command("clear", "Clear the terminal and start a new chat", "[name]", true, .send),
        Command("subagents", "Switch between this session's subagents", nil, false, .view),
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

    /// Completion entries: built-ins first, then skills whose name no built-in takes; `terminal` false leaves out the
    /// commands that need the TUI.
    static func completions(skills: [CodexSkill], terminal: Bool) -> [SlashCommandInfo] {
        let commands = builtIns.filter { terminal || $0.handling == .server }
        let names = Set(builtIns.map(\.name))
        return commands.map(\.info) + skills.filter { !names.contains($0.name) }.map(\.info)
    }

    static func route(_ command: SlashCommand, skills: [CodexSkill]) -> CodexCommandRoute {
        guard let builtIn = Self.command(named: command.name) else {
            guard let skill = skills.first(where: { $0.name == command.name }) else { return .prompt }
            return .skill(skill, prompt: command.arguments)
        }
        let arguments = builtIn.takesArguments ? command.arguments : ""
        switch builtIn.handling {
        case .view:
            // With arguments these commands act without a view, except the ones whose arguments pick a view. In a Git
            // checkout `/new` and `/fork` ask where the conversation runs (`show_session_checkout_picker`), name or not.
            let viewWithArguments = ["keymap", "usage", "side", "btw", "new", "fork"]
            return arguments.isEmpty || viewWithArguments.contains(builtIn.name) ? .terminalView : .terminal
        case .send:
            return .terminal
        case .server:
            return serverRoute(builtIn.name, arguments: arguments)
        }
    }

    /// The TUI opens a view for `command`, so the chat shows the terminal while it is open.
    static func opensView(_ command: SlashCommand) -> Bool {
        route(command, skills: []) == .terminalView
    }

    /// The TUI refuses `command` while a turn runs (`available_during_task` false; it prints "'/<name>' is disabled
    /// while a task is in progress." in its own history only).
    static func refusedDuringTurn(_ command: SlashCommand) -> Bool {
        guard let name = Self.command(named: command.name)?.name else { return false }
        return unavailableDuringTurn.contains(name)
    }

    private static let unavailableDuringTurn: Set<String> = [
        "new", "delete", "fork", "init", "compact", "recap", "export", "keymap", "tui", "vim", "experimental", "memories",
        "import", "review", "plan", "cd", "clear", "logout", "config", "theme",
    ]

    private static func serverRoute(_ name: String, arguments: String) -> CodexCommandRoute {
        switch name {
        case "compact":
            return .compact
        case "review":
            // Without arguments the TUI offers its presets (branch and commit pickers) in a view.
            return arguments.isEmpty ? .terminalView : .review(instructions: arguments)
        case "rename":
            return arguments.isEmpty ? .terminalView : .rename(arguments)
        case "goal":
            switch arguments.lowercased() {
            case "": return .goal(.show)
            case "clear": return .goal(.clear)
            case "pause": return .goal(.status("paused"))
            case "resume": return .goal(.status("active"))
            case "edit": return .terminalView
            default: return .goal(.set(arguments))
            }
        case "mcp":
            switch arguments.lowercased() {
            case "": return .mcp(verbose: false)
            case "verbose": return .mcp(verbose: true)
            // `login` runs the OAuth flow of the TUI; other arguments get its usage message.
            default: return .terminal
            }
        case "skills":
            return .skills
        case "hooks":
            return .hooks
        case "plan":
            return .plan(prompt: arguments.isEmpty ? nil : arguments)
        case "model":
            guard !arguments.isEmpty else { return .terminalView }
            return modelRoute(arguments) ?? .terminal
        case "permissions":
            // Permission profiles (`permissionProfile/list`) are not the presets the chat offers; the TUI resolves them.
            return arguments.isEmpty ? .terminalView : .terminal
        default:
            return .terminal
        }
    }

    /// `/model <model> [--reasoning=<level>]` or `/model --reasoning <level>`; nil for anything else (`--speed`, extra
    /// words), which the TUI handles or rejects with its usage message.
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
