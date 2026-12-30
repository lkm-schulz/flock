import AgentKit
import Foundation
import HerdrKit

package enum AgentCLI {
    package static func executable(_ provider: Provider) throws -> String {
        switch provider {
        case .claude: return try runtimeExecutable("claude")
        case .antigravity: return try runtimeExecutable("agy")
        case .codex:
            guard let path = ExecutableLookup.find("codex"), path.hasPrefix("/") else {
                throw RuntimeError("codex: executable not found")
            }
            return path
        case .terminal: throw RuntimeError("Terminal: agent settings unavailable")
        }
    }

    package static func run(_ provider: Provider, _ arguments: [String], directory: String,
                            timeout: TimeInterval = 15) async throws -> Data {
        let command = try executable(provider)
        let result = try await execute(command, arguments, directory: directory, timeout: timeout)
        guard result.status == 0 else {
            // CLI errors may echo private URLs, headers or environment values.
            throw RuntimeError("\(provider.name): command exited with status \(result.status)")
        }
        return result.data
    }

    /// Account a newly started process of the agent uses in `directory`.
    static func account(_ provider: Provider, in directory: String) async throws -> AccountReport {
        let args = provider == .claude ? ["auth", "status", "--json"] : ["login", "status"]
        let result = try await execute(executable(provider), args, directory: directory,
                                       timeout: 15, includeErrors: provider == .codex)
        return try account(provider, status: result.status, data: result.data)
    }

    static func account(_ provider: Provider, status: Int32, data: Data) throws -> AccountReport {
        struct ClaudeStatus: Decodable {
            var loggedIn: Bool
            var apiProvider: String?
            var apiKeySource: String?
            var email: String?
            var subscriptionType: String?
            var loginExpiresAt: JSONValue?
        }
        if provider == .claude, status == 0 || status == 1 {
            let account = try JSONDecoder().decode(ClaudeStatus.self, from: data)
            if let provider = account.apiProvider, provider != "firstParty" {
                let names = ["bedrock": "Amazon Bedrock", "vertex": "Google Vertex AI", "foundry": "Microsoft Foundry"]
                return .external(provider: names[provider] ?? provider)
            }
            if !account.loggedIn { return .signedOut }
            // Signing in or out in Claude Code doesn't change these.
            if let source = account.apiKeySource, ["ANTHROPIC_API_KEY", "apiKeyHelper"].contains(source) {
                return .external(provider: "API key (\(source))")
            }
            if status == 0 {
                return .signedIn(name: account.email, plan: account.subscriptionType?.capitalized,
                                 revision: account.loginExpiresAt.map { JSONText.serialized($0) })
            }
        }
        if provider == .codex {
            if status == 0 { return .signedIn(name: nil) }
            if status == 1, String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).contains("Not logged in") {
                return .signedOut
            }
        }
        throw RuntimeError("\(provider.name): account check exited with status \(status)")
    }

    package static func execute(_ executable: String, _ arguments: [String], directory: String, timeout: TimeInterval,
                        includeErrors: Bool = false) async throws -> (status: Int32, data: Data) {
        // An anonymous file prevents a child holding a pipe open past the deadline.
        guard let output = tmpfile() else { throw RuntimeError("Agent output: temporary file unavailable") }
        defer { fclose(output) }
        let result = FileHandle(fileDescriptor: fileno(output), closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory)
        process.arguments = arguments
        process.standardOutput = result
        process.standardError = includeErrors ? result : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        let name = URL(filePath: executable).lastPathComponent
        let deadline = ContinuousClock.now + .seconds(timeout)
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw RuntimeError("\(name): command timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try result.seek(toOffset: 0)
        return (process.terminationStatus, try result.readToEnd() ?? Data())
    }
}
