import AgentKit
@testable import FlockKit
import Foundation
import Testing

struct AgentSettingsTests {
    @Test func commandsWithArgumentsStayWithTheProvider() {
        #expect(AgentPreferencesPage.path(.init("mcp"), provider: .claude) == [.mcp])
        #expect(AgentPreferencesPage.path(.init("config"), provider: .claude) == [])
        #expect(AgentPreferencesPage.path(.init("mcp", arguments: "verbose"), provider: .codex) == nil)
        #expect(AgentPreferencesPage.path(.init("permissions", arguments: "read-only"), provider: .codex) == nil)
        #expect(AgentPreferencesPage.path(.init("mcp", arguments: "login docs"), provider: .codex) == [.mcp])
        #expect(AgentPreferencesPage.path(.init("diff"), provider: .antigravity) == nil)
    }

    @Test func runnerIsolatesOutput() async throws {
        let result = try await AgentCLI.execute("/bin/sh", ["-c", "echo warning >&2; echo ok"], directory: "/", timeout: 5)
        #expect(result.data == Data("ok\n".utf8))
    }

    @Test func signedOutDiffersFromFailure() throws {
        let claude = Data(#"{"loggedIn":false}"#.utf8)
        #expect(try AgentCLI.account(.claude, status: 1, data: claude) == .signedOut)
        #expect(try AgentCLI.account(.codex, status: 1, data: Data("Not logged in\n".utf8)) == .signedOut)
        #expect(throws: Error.self) { try AgentCLI.account(.codex, status: 1, data: Data("Invalid configuration".utf8)) }
    }

    @Test func runnerEnforcesDeadline() async {
        await #expect(throws: RuntimeError.self) {
            try await AgentCLI.execute("/bin/sleep", ["10"], directory: "/", timeout: 0.1)
        }
    }
}
