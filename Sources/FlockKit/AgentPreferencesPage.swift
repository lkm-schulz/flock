import AgentKit
import Foundation

/// Subpage of the settings of one agent.
package enum AgentPreferencesPage: String, CaseIterable {
    case account = "Account"
    case mcp = "MCP Servers"
    case plugins = "Plugins"
    case extensions = "Skills, Hooks & Agents"
    case instructions = "Instructions & Memory"
    case files = "Configuration Files"

    package var commands: [String] {
        switch self {
        case .account: ["doctor"]
        case .mcp: ["mcp"]
        case .plugins: ["plugin"]
        case .extensions: ["skills", "hooks", "agents"]
        case .instructions: ["memory"]
        case .files: []
        }
    }

    /// Commands answered by the main settings page of an agent.
    package static let mainCommands = ["config", "permissions"]

    /// The pages to open below the main settings page of the agent; empty is the main page. Nil leaves `command` to
    /// the agent.
    package static func path(_ command: SlashCommand, provider: Provider) -> [Self]? {
        if command.arguments.isEmpty {
            if mainCommands.contains(command.name) { return [] }
            return allCases.first { $0.commands.contains(command.name) }.map { [$0] }
        }
        if provider == .codex, command.name == "mcp", command.arguments.hasPrefix("login ") { return [.mcp] }
        return nil
    }
}
