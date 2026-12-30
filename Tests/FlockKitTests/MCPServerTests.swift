@testable import FlockKit
import Foundation
import Testing

struct MCPServerTests {
    @Test func claudeFilesGiveScopeWithoutSecrets() throws {
        let user = Data(#"""
        {"mcpServers":{"docs":{"type":"http","url":"https://example.com/private?key=hidden"},"shared":{"command":"/bin/user"}},
         "projects":{"/work":{"mcpServers":{"shared":{"command":"/bin/local","env":{"TOKEN":"hidden"}}}},
                     "/other":{"mcpServers":{"unrelated":{"command":"x"}}}}}
        """#.utf8)
        let project = Data(#"{"mcpServers":{"team":{"type":"sse","url":"https://team.example.com/sse"}}}"#.utf8)
        let servers = try MCPServer.claudeConfigured(directory: "/work", user: user, project: project)
        #expect(servers.map(\.name) == ["shared", "team", "docs"])
        #expect(servers.map(\.scope) == ["local", "project", "user"])
        #expect(servers.map(\.endpoint) == ["local", "team.example.com", "example.com"])
        #expect(servers.map(\.transport) == ["stdio", "sse", "http"])
        #expect(servers[0].environment == ["TOKEN"])

        let checked = [MCPServer(name: "docs", status: "Connected"), MCPServer(name: "plugin:a:b", status: "Connected")]
        let merged = MCPServer.merge(checked: checked, configured: servers)
        #expect(merged.map(\.status) == ["Connected", "Connected"])
        #expect(merged.map(\.scope) == ["user", nil])
        #expect(try MCPServer.claudeConfigured(directory: "/work", user: nil, project: nil).isEmpty)
    }

    @Test func claudeChecksPreserveApprovalAndTrustStates() throws {
        let output = """
        Checking MCP server health…

        plugin:demo:server: true - - Not checked (folder not trusted)
        pending: https://example.com (HTTP) - ⏸ Pending approval (run `claude` to approve)
        closed: true - ✘ Failed to connect
        """
        let servers = try MCPServer.decode(Data(output.utf8), provider: .claude)
        #expect(servers.map(\.name) == ["plugin:demo:server", "pending", "closed"])
        #expect(servers.map(\.status) == ["Not checked", "Pending approval", "Failed to connect"])
        #expect(throws: Error.self) { try servers[1].removeArguments(.claude) }
    }

    @Test func codexPreservesOnlyPublicTransportDetails() throws {
        let output = """
        [{"name":"docs","enabled":true,"auth_status":"not_logged_in",
          "transport":{"type":"streamable_http","url":"https://example.com/private?secret=hidden",
                       "bearer_token_env_var":"DOCS_TOKEN"}},
         {"name":"tool","enabled":false,"transport":{"type":"stdio","command":"/bin/true","env":{"KEY":"hidden"}}}]
        """
        let servers = try MCPServer.decode(Data(output.utf8), provider: .codex)
        #expect(servers.map(\.status) == ["Sign in required", "Disabled"])
        #expect(servers.map(\.environment) == [["DOCS_TOKEN"], ["KEY"]])
        #expect(servers.map(\.endpoint) == ["example.com", "true"])
    }

    @Test func antigravityListsDoNotClaimConnectivity() throws {
        let output = "NAME  TYPE  STATUS  COMMAND/URL\nlocal stdio enabled true -v\nremote http disabled https://example.com"
        let servers = try MCPServer.decode(Data(output.utf8), provider: .antigravity)
        #expect(servers.map(\.status) == ["Enabled", "Disabled"])
        let mixed = Data((output + "\nextra websocket enabled ws://example.com").utf8)
        #expect(try MCPServer.decode(mixed, provider: .antigravity).last?.name == "extra")
        let malformed = Data((output + "\nunknown").utf8)
        #expect(throws: Error.self) { try MCPServer.decode(malformed, provider: .antigravity) }
        #expect(try MCPServer.decode(Data("No MCP servers configured.".utf8), provider: .antigravity).isEmpty)
        #expect(throws: Error.self) { try MCPServer.decode(Data("unexpected".utf8), provider: .antigravity) }
    }

    @Test func scopedAddAndRemoveKeepArgumentsSeparate() throws {
        var addition = MCPAddition()
        addition.name = "server"
        addition.scope = "project"
        addition.http = false
        addition.target = "/bin/tool"
        addition.arguments = "-v\ntwo words"
        let args = try addition.command(.claude, existing: [])
        #expect(args == ["mcp", "add", "--scope", "project", "--transport", "stdio", "server", "--", "/bin/tool", "-v", "two words"])
        let server = MCPServer(name: "server", status: "Configured", scope: "project")
        #expect(try server.removeArguments(.claude) == ["mcp", "remove", "--scope", "project", "server"])
        #expect(throws: Error.self) { try addition.command(.antigravity, existing: [server]) }
        addition.http = true
        addition.target = "https://user:password@example.com"
        #expect(throws: Error.self) { try addition.command(.codex, existing: []) }
        addition.target = "https://example.com"
        #expect(try addition.command(.codex, existing: []) == ["mcp", "add", "server", "--url", "https://example.com"])
    }
}
