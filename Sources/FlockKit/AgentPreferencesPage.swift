import AgentKit
import Foundation

package enum AgentPreferencesPage: String, CaseIterable {
    case mcp = "MCP Servers"
    case defaults = "Model & Behavior"
    case permissions = "Permissions"
    case extensions = "Plugins, Skills, Hooks & Agents"
    case instructions = "Instructions & Memory"
    case advanced = "Advanced Configuration"
    case account = "Account & Diagnostics"

    package var commands: [String] {
        switch self {
        case .mcp: ["mcp"]
        case .extensions: ["plugin", "skills", "hooks", "agents"]
        case .instructions: ["memory"]
        case .advanced: ["config"]
        case .permissions: ["permissions"]
        case .account: ["doctor"]
        case .defaults: []
        }
    }

    package static func destination(_ command: SlashCommand, provider: Provider) -> Self? {
        if command.arguments.isEmpty { return allCases.first { $0.commands.contains(command.name) } }
        if provider == .codex, command.name == "mcp", command.arguments.hasPrefix("login ") { return .mcp }
        return nil
    }
}
