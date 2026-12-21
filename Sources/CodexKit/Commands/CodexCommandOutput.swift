import AgentKit
import Foundation
import HerdrKit

/// Command output for the app-server results of `/mcp`, `/skills`, `/hooks` and `/goal`, as the chat shows it. Pure.
///
/// Contract: names and headings are bold, details dim; lists of names wrap and descriptions are cut at `lineWidth`
/// characters, since the chat does not wrap command output; an empty result reads as one sentence that names how to
/// add an entry. Enum values of the app-server (`notLoggedIn`) read as words (`not logged in`).
enum CodexCommandOutput {
    /// Note under a command typed into the TUI without a view: the TUI prints its result and errors to the terminal
    /// only.
    static let inTerminal = StyledText(spans: [.init("Ran in the terminal; its output shows in the Terminal view.", style: .init(dim: true))])

    /// `mcpServerStatus/list` pages, servers in name order; `verbose` adds tool descriptions and resource counts.
    static func mcp(_ servers: [JSONValue], verbose: Bool) -> StyledText {
        let text = Builder()
        guard !servers.isEmpty else {
            text.line("No MCP servers configured. Add one with codex mcp add or in config.toml under [mcp_servers].")
            return text.result
        }
        text.bold("MCP servers (\(servers.count))").newline()
        let sorted = servers.sorted { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }
        for server in sorted {
            let tools = server["tools"]?.objectValue ?? [:]
            var details: [String] = []
            if let status = server["runtimeStatus"]?.stringValue { details.append(words(status)) }
            if let auth = server["authStatus"]?.stringValue, auth != "unsupported", auth != "unknown" { details.append(words(auth)) }
            details.append(tools.count == 1 ? "1 tool" : "\(tools.count) tools")
            text.plain("• ").bold(server["name"]?.stringValue ?? "?").dim("  " + details.joined(separator: " · ")).newline()
            if let error = server["toolsError"]?.stringValue { text.plain("    ").dim("Tools unavailable: \(error)").newline() }
            if verbose {
                for name in tools.keys.sorted() {
                    text.plain("    \(name)")
                    if let description = tools[name]?["description"]?.stringValue.map(ItemMapper.firstLine), !description.isEmpty {
                        text.dim("  \(clipped(description))")
                    }
                    text.newline()
                }
                let resources = server["resources"]?.arrayValue?.count ?? 0
                let templates = server["resourceTemplates"]?.arrayValue?.count ?? 0
                if resources + templates > 0 {
                    text.plain("    ").dim("\(resources) resources, \(templates) resource templates").newline()
                }
            } else if !tools.isEmpty {
                for line in wrapped(tools.keys.sorted(), width: lineWidth) { text.plain("    ").dim(line).newline() }
            }
        }
        return text.result
    }

    static func skills(_ skills: [CodexSkill]) -> StyledText {
        let text = Builder()
        guard !skills.isEmpty else {
            text.line("No skills found. Add one as <name>/SKILL.md under $CODEX_HOME/skills or .codex/skills of the project.")
            return text.result
        }
        text.bold("Skills (\(skills.count))").newline()
        for skill in skills {
            text.plain("• ").bold(skill.name)
            if let scope = skill.scope { text.dim("  \(scope)") }
            text.newline()
            if let description = skill.description, !description.isEmpty {
                text.plain("    \(clipped(ItemMapper.firstLine(description)))").newline()
            }
        }
        text.dim("Use a skill with /<name> and a prompt.").newline()
        return text.result
    }

    /// `hooks/list` entries: hooks grouped by event, then warnings and errors.
    static func hooks(_ entries: [JSONValue]) -> StyledText {
        let text = Builder()
        let hooks = entries.flatMap { $0["hooks"]?.arrayValue ?? [] }
            .sorted { ($0["displayOrder"]?.intValue ?? 0) < ($1["displayOrder"]?.intValue ?? 0) }
        let warnings = entries.flatMap { $0["warnings"]?.arrayValue ?? [] }.compactMap(\.stringValue)
        let errors = entries.flatMap { $0["errors"]?.arrayValue ?? [] }
        if hooks.isEmpty {
            text.line("No hooks configured. Add them in hooks.json or config.toml of $CODEX_HOME or the project.")
        } else {
            text.bold("Hooks (\(hooks.count))").newline()
            var events: [String] = []
            var byEvent: [String: [JSONValue]] = [:]
            for hook in hooks {
                let event = hook["eventName"]?.stringValue ?? "unknown"
                if byEvent[event] == nil { events.append(event) }
                byEvent[event, default: []].append(hook)
            }
            for event in events {
                text.bold(event.prefix(1).uppercased() + event.dropFirst()).newline()
                for hook in byEvent[event] ?? [] {
                    text.plain("• \(handler(hook))")
                    var details: [String] = []
                    if let matcher = hook["matcher"]?.stringValue, !matcher.isEmpty { details.append("matcher \(matcher)") }
                    if hook["enabled"]?.boolValue == false { details.append("disabled") }
                    if let trust = hook["trustStatus"]?.stringValue, trust != "trusted", trust != "managed" { details.append(words(trust)) }
                    if let source = hook["source"]?.stringValue { details.append(words(source)) }
                    if !details.isEmpty { text.dim("  " + details.joined(separator: " · ")) }
                    text.newline()
                }
            }
        }
        for warning in warnings { text.dim("Warning: \(warning)").newline() }
        for error in errors {
            text.dim("Error: \(error["path"]?.stringValue ?? ""): \(error["message"]?.stringValue ?? "")").newline()
        }
        return text.result
    }

    /// `thread/goal/get` or `thread/goal/set` result; `goal` nil or null: no goal.
    static func goal(_ goal: JSONValue?) -> StyledText {
        let text = Builder()
        guard let goal, goal != .null, let objective = goal["objective"]?.stringValue else {
            text.line("No goal set. Set one with /goal <objective>.")
            return text.result
        }
        text.bold("Goal").dim("  " + words(goal["status"]?.stringValue ?? "active")).newline()
        text.plain(objective).newline()
        var usage: [String] = []
        if let tokens = goal["tokensUsed"]?.intValue {
            let budget = goal["tokenBudget"]?.intValue.map { " of \($0)" } ?? ""
            usage.append("\(tokens)\(budget) tokens")
        }
        if let seconds = goal["timeUsedSeconds"]?.intValue, seconds > 0 { usage.append(duration(seconds)) }
        if !usage.isEmpty { text.dim(usage.joined(separator: " · ")).newline() }
        text.dim("/goal pause, /goal resume, /goal clear").newline()
        return text.result
    }

    static func goalCleared(_ cleared: Bool) -> StyledText {
        let text = Builder()
        text.line(cleared ? "Goal cleared." : "No goal to clear.")
        return text.result
    }

    private static func handler(_ hook: JSONValue) -> String {
        switch hook["handlerType"]?.stringValue {
        case "command": hook["command"]?.stringValue ?? "command"
        case "mcpTool": "\(hook["server"]?.stringValue ?? "?").\(hook["tool"]?.stringValue ?? "?")"
        case let type?: words(type)
        case nil: "hook"
        }
    }

    /// Characters per line: the chat shows command output without wrapping, like terminal output.
    static let lineWidth = 96

    /// `items` joined by commas into lines of at most `width` characters (an item longer than that gets its own line).
    static func wrapped(_ items: [String], width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for item in items {
            let piece = line.isEmpty ? item : ", " + item
            if !line.isEmpty, line.count + piece.count + 1 > width {
                lines.append(line + ",")
                line = item
            } else {
                line += piece
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    /// `text` cut to `lineWidth` characters with an ellipsis.
    static func clipped(_ text: String) -> String {
        text.count <= lineWidth ? text : String(text.prefix(lineWidth - 1)) + "…"
    }

    /// `notLoggedIn` as `not logged in`; `oAuth` as `OAuth`.
    static func words(_ value: String) -> String {
        if value.lowercased() == "oauth" { return "OAuth" }
        var result = ""
        for character in value {
            if character.isUppercase, !result.isEmpty { result.append(" ") }
            result.append(contentsOf: character.lowercased())
        }
        return result
    }

    private static func duration(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds)s" : seconds < 3600 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }

    private final class Builder {
        private var spans: [StyledText.Span] = []

        var result: StyledText {
            var spans = spans
            if let last = spans.last, last.text.hasSuffix("\n") { spans[spans.count - 1].text.removeLast() }
            return StyledText(spans: spans)
        }

        @discardableResult func plain(_ text: String) -> Self { append(text, StyledText.Style()) }
        @discardableResult func bold(_ text: String) -> Self { append(text, StyledText.Style(bold: true)) }
        @discardableResult func dim(_ text: String) -> Self { append(text, StyledText.Style(dim: true)) }
        @discardableResult func newline() -> Self { plain("\n") }
        func line(_ text: String) { plain(text + "\n") }

        @discardableResult private func append(_ text: String, _ style: StyledText.Style) -> Self {
            spans.append(StyledText.Span(text, style: style))
            return self
        }
    }
}
