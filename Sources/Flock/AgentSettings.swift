import AgentKit
import AntigravityKit
import ClaudeKit
import CodexKit
import FlockKit
import KeymapKit

extension FlockIntegration {
    var chatKeySettings: (any ChatKeySettings)? {
        switch provider {
        case .claude: ClaudeChatKeySettings()
        case .codex: CodexChatKeySettings(codexHome: CodexIntegration.defaultCodexHome)
        case .antigravity: AntigravityChatKeySettings(geminiHome: AntigravityIntegration.defaultGeminiHome)
        case .terminal: nil
        }
    }

    func setup() async -> IntegrationSetup {
        let command: String
        let path: String?
        let summary: String
        switch provider {
        case .claude:
            command = "claude"
            path = try? runtimeExecutable(command)
            summary = "Flock uses the Claude Code command line directly. No hooks are required."
        case .codex:
            command = "codex"
            path = ExecutableLookup.find(command)
            summary = "Flock connects to the local Codex app server."
        case .antigravity:
            command = "agy"
            path = try? runtimeExecutable(command)
            summary = "Flock uses the Agent Client Protocol to connect to Antigravity."
        case .terminal: return IntegrationSetup()
        }
        let state: IntegrationSetup.Component.State = path.map { .installed(path: $0) } ?? .missing
        let health = provider == .codex ? try? await FlockClient().perform(.pending(.codex)) : nil
        let problem = health?.orphanedCodexPID.map(Self.orphanedDaemon)
        return IntegrationSetup(
            components: [.init(id: command, title: command, detail: summary, state: state)],
            summary: summary, problem: path == nil ? "Install the \(displayName) command line to start sessions." : problem?.message,
            notice: health?.codexVersionNotice, actions: [problem?.action].compactMap { $0 }
        )
    }
}
