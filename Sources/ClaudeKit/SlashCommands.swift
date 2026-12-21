import AgentKit
import Foundation
import HerdrKit

/// Slash commands available to a Claude Code session, for completion in the prompt field.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - Each name appears once; on a clash, the first source in order built-in, project, user, plugin wins.
/// - Never throws: unreadable files and directories are skipped.
public protocol SlashCommandCatalog: Sendable {
    /// `projectDirectory` adds the commands and skills of that project; nil lists built-in, user and plugin ones.
    func commands(projectDirectory: URL?) async -> [SlashCommandInfo]
}

/// `SlashCommandCatalog` over the Claude Code configuration on disk: custom commands (`commands/**/*.md`), skills
/// (`skills/<name>/SKILL.md`, except `user-invocable: false`) and the commands and skills of plugins that
/// `installed_plugins.json` lists and `enabledPlugins` enables. Reads the files on every call.
public struct FileSlashCommandCatalog: SlashCommandCatalog {
    /// Directory holding `settings.json`, `commands`, `skills` and `plugins`; default `~/.claude`.
    public let claudeDirectory: URL

    public init(claudeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude")) {
        self.claudeDirectory = claudeDirectory
    }

    public func commands(projectDirectory: URL?) async -> [SlashCommandInfo] {
        let projectClaude = projectDirectory?.appending(path: ".claude")
        var all = Self.builtIns
        if let projectClaude {
            all += Self.commands(in: projectClaude, prefix: "", source: .project)
        }
        all += Self.commands(in: claudeDirectory, prefix: "", source: .user)
        for plugin in enabledPlugins(projectDirectory: projectDirectory) {
            all += Self.commands(in: plugin.path, prefix: plugin.name + ":", source: .plugin(plugin.name))
        }
        var seen = Set<String>()
        return all.filter { seen.insert($0.name).inserted }
    }

    /// Commands of `<root>/commands` and skills of `<root>/skills`.
    static func commands(in root: URL, prefix: String, source: SlashCommandSource) -> [SlashCommandInfo] {
        let manager = FileManager.default
        var result: [SlashCommandInfo] = []
        let commands = root.appending(path: "commands")
        if let files = manager.subpaths(atPath: commands.path) {
            for relative in files.sorted() where relative.hasSuffix(".md") {
                guard let text = try? String(contentsOf: commands.appending(path: relative), encoding: .utf8) else { continue }
                let name = relative.dropLast(3).split(separator: "/").joined(separator: ":")
                let (fields, body) = Frontmatter.parse(text)
                let firstLine = body.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                result.append(SlashCommandInfo(
                    name: prefix + name, description: fields["description"] ?? firstLine,
                    argumentHint: fields["argument-hint"], source: source
                ))
            }
        }
        let skills = root.appending(path: "skills")
        let directories = (try? manager.contentsOfDirectory(at: skills, includingPropertiesForKeys: nil)) ?? []
        for directory in directories.sorted(by: { $0.path < $1.path }) {
            guard let text = try? String(contentsOf: directory.appending(path: "SKILL.md"), encoding: .utf8) else {
                continue
            }
            let fields = Frontmatter.parse(text).fields
            if fields["user-invocable"] == "false" { continue }
            result.append(SlashCommandInfo(
                name: prefix + (fields["name"] ?? directory.lastPathComponent), description: fields["description"],
                argumentHint: fields["argument-hint"], source: source
            ))
        }
        return result
    }

    /// Install paths of the plugins enabled for the project: project settings override user settings.
    func enabledPlugins(projectDirectory: URL?) -> [(name: String, path: URL)] {
        var enabled: [String: Bool] = [:]
        var settingsFiles = [claudeDirectory.appending(path: "settings.json")]
        if let projectDirectory {
            settingsFiles += [".claude/settings.json", ".claude/settings.local.json"]
                .map { projectDirectory.appending(path: $0) }
        }
        for file in settingsFiles {
            guard let data = try? Data(contentsOf: file), let json = try? JSONValue.parse(data),
                  let plugins = json["enabledPlugins"]?.objectValue else { continue }
            for (key, value) in plugins { enabled[key] = value.boolValue ?? false }
        }
        let registry = claudeDirectory.appending(path: "plugins/installed_plugins.json")
        guard let data = try? Data(contentsOf: registry), let json = try? JSONValue.parse(data),
              let installed = json["plugins"]?.objectValue else { return [] }
        return installed.keys.sorted().compactMap { key in
            guard enabled[key] == true else { return nil }
            let installs = installed[key]?.arrayValue ?? []
            // A project-scoped install applies only inside its project.
            let install = installs.first { install in
                guard install["scope"]?.stringValue == "project" || install["scope"]?.stringValue == "local" else {
                    return true
                }
                return install["projectPath"]?.stringValue == projectDirectory?.path
            }
            guard let path = install?["installPath"]?.stringValue else { return nil }
            let name = String(key.split(separator: "@", maxSplits: 1).first ?? Substring(key))
            return (name, URL(filePath: path))
        }
    }

    /// Built-in commands of Claude Code 2.1.326 that work in a running interactive session, from the command table in
    /// the binary; account, setup and feature-flagged commands are left out.
    public static let builtIns: [SlashCommandInfo] = [
        ("add-dir", "Add a working directory", "<path>"),
        ("branch", "Create a branch of the current conversation at this point", nil),
        ("btw", "Ask a side question without interrupting Claude", "<question>"),
        ("clear", "Start a new session with empty context", nil),
        ("compact", "Free up context by summarizing the conversation so far", "[instructions]"),
        ("config", "Open settings", nil),
        ("context", "Show what fills the context", nil),
        ("copy", "Copy the last response to clipboard", nil),
        ("diff", "View uncommitted changes and per-turn diffs", nil),
        ("doctor", "Diagnose the Claude Code installation", nil),
        ("effort", "Set the model's effort level", "[low|medium|high|xhigh|max|auto]"),
        ("exit", "Exit Claude Code", nil),
        ("export", "Export this session to a file or clipboard", nil),
        ("fast", "Toggle fast mode", nil),
        ("fork", "Copy this conversation into a new background session", nil),
        ("goal", "Set a goal Claude checks before stopping", "<goal>"),
        ("help", "Show help and available commands", nil),
        ("hooks", "View hook configurations for tool events", nil),
        ("init", "Initialize a new CLAUDE.md file with codebase documentation", nil),
        ("mcp", "Manage MCP servers", nil),
        ("memory", "Edit CLAUDE.md files and memory settings", nil),
        ("model", "Set the AI model for Claude Code", "<model>"),
        ("output-style", "List output styles or switch to one", "[style]"),
        ("permissions", "Manage allow and deny tool permission rules", nil),
        ("plan", "Turn on plan mode or view the plan", nil),
        ("plugin", "Manage Claude Code plugins", nil),
        ("recap", "Generate a one-line session recap now", nil),
        ("reload-plugins", "Activate pending plugin changes in the current session", nil),
        ("reload-skills", "Pick up skills added or changed on disk during this session", nil),
        ("rename", "Rename the current conversation", "<name>"),
        ("resume", "Resume a previous session", nil),
        ("rewind", "Restore the conversation and code to an earlier point", nil),
        ("skills", "List available skills", nil),
        ("status", "Show version, account, model, MCP servers and setup warnings", nil),
        ("tasks", "View and manage everything running in the background", nil),
        ("theme", "Change the theme", nil),
        ("usage", "Show session cost, plan usage, and activity stats", nil),
    ].map { SlashCommandInfo(name: $0.0, description: $0.1, argumentHint: $0.2, source: .builtIn) }
}

/// Minimal YAML frontmatter reader for command and skill files: top-level `key: value` pairs with plain, quoted, or
/// block (`>`, `|`) scalars. Nested mappings and lists are skipped.
enum Frontmatter {
    static func parse(_ text: String) -> (fields: [String: String], body: Substring) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return ([:], Substring(text)) }
        var fields: [String: String] = [:]
        var index = 1
        while index < end {
            let line = lines[index]
            index += 1
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix(">") || value.hasPrefix("|") {
                var block: [String] = []
                while index < end, lines[index].hasPrefix(" ") || lines[index].hasPrefix("\t") || lines[index].isEmpty {
                    block.append(lines[index].trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                value = block.joined(separator: value.hasPrefix(">") ? " " : "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            fields[key] = value
        }
        let bodyStart = lines[end].endIndex < text.endIndex ? text.index(after: lines[end].endIndex) : text.endIndex
        return (fields, text[bodyStart...])
    }
}
