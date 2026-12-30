import Foundation

/// The terminal runs the provider directly. Neither the directory nor the session ID is shell input.
struct CLIResume: Sendable {
    let provider: Provider
    let directory: String
    let sessionID: String
    var additionalDirectories: [String] = []
    var agentRole: String?

    // An existing hc server inherits the provider homes of whoever started the server.
    // Forward only paths. Never put credentials or the full environment in the argument vector.
    func program(executable: String, environment: [String: String]) -> [String] {
        let keys = ["HOME", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "GEMINI_CLI_HOME"]
        var result = ["/usr/bin/env", "-u", "CLAUDECODE"]
        for key in keys where environment[key] == nil { result += ["-u", key] }
        for key in keys {
            if let value = environment[key] { result.append("\(key)=\(value)") }
        }
        if provider == .claude || provider == .antigravity {
            let hooks = provider == .claude ? "claude-hooks" : "antigravity-hooks"
            result.append("HERDR_VIEW_DIR=\(FlockPaths.directory.appending(path: hooks).path)")
        }
        return result + [executable] + arguments
    }

    var arguments: [String] {
        let base: [String] = switch provider {
        case .claude: ["--resume", sessionID]
        case .codex: ["resume", sessionID]
        case .antigravity: ["--conversation", sessionID]
        case .terminal: []
        }
        return base + (agentRole.map { ["--agent", $0] } ?? []) + additionalDirectories.flatMap { ["--add-dir", $0] }
    }
}

/// A failed listing leaves ownership with the terminal until the next successful check.
protocol HandoffTerminals: Sendable {
    func validate(_ resume: CLIResume) throws
    func launch(_ resume: CLIResume, name: String) throws
    func list(in endpoints: [String: String], includingFinished: Bool) throws -> CoreTerminals
    func removeFinished(_ address: String, in endpoints: [String: String]) throws
}

extension HandoffTerminals {
    func live(in endpoints: [String: String]) throws -> [Catalog.Workspace] {
        try list(in: endpoints, includingFinished: false).workspaces
    }
}

struct CoreHandoffTerminals: HandoffTerminals {
    func validate(_ resume: CLIResume) throws {
        _ = try runtimeExecutable("hc")
        _ = try AgentCLI.executable(resume.provider)
    }

    func launch(_ resume: CLIResume, name: String) throws { try CoreTerminals.startCLI(resume, name: name) }
    func list(in endpoints: [String: String], includingFinished: Bool) throws -> CoreTerminals {
        try CoreTerminals.list(in: endpoints, includingFinished: includingFinished)
    }

    func removeFinished(_ address: String, in endpoints: [String: String]) throws {
        try CoreTerminals.removeFinished(address, in: endpoints)
    }
}
