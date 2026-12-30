@testable import FlockKit
import Foundation
import HerdrKit
import Testing

struct SessionMCPServerTests {
    @Test func claudeStatusIncludesOnlyCatalogFields() throws {
        let reply: JSONValue = [
            "mcpServers": [
                ["name": "demo", "status": "connected",
                 "config": ["env": ["TOKEN": "private-value"]],
                 "tools": [["name": "example", "annotations": ["title": "private-value"]]]],
                ["name": "other", "status": "failed", "error": "private-value"],
            ],
        ]
        let servers = try SessionMCPServer.claude(reply)
        let encoded = try JSONEncoder().encode(FlockUpdate(sessionMCP: servers))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-value"))
        let decoded = try #require(JSONDecoder().decode(FlockUpdate.self, from: encoded).sessionMCP)
        #expect(decoded.map(\.status) == ["Connected", "Connection failed"])
        #expect(decoded[0].tools.map(\.name) == ["example"])
        #expect(decoded[1].tools.isEmpty)
        #expect(throws: Error.self) { try SessionMCPServer.claude([:]) }
    }

    @Test func codexSeparatesCachedToolsFromHealthAndFiltersParameters() throws {
        let reply: [JSONValue] = [
            ["name": "docs", "runtimeStatus": "authenticationRequired", "authStatus": "notLoggedIn",
             "httpUrl": "https://example.org/private-value",
             "tools": [
                "find": ["description": "Search articles", "inputSchema": [
                    "required": ["topic"],
                    "properties": ["topic": ["type": "string", "default": "private-value"]],
                ]],
                "view": ["name": "view"],
             ]],
            ["name": "offline", "toolsError": "private-value", "tools": [:]],
        ]
        let servers = try SessionMCPServer.codex(reply)
        #expect(servers[0].status == "Sign in required")
        #expect(servers[1].status == "Status unavailable · Tools unavailable")
        #expect(servers[0].filtered(by: "docs")?.tools.count == 2)
        #expect(servers[0].filtered(by: "VIEW")?.tools.map(\.name) == ["view"])
        #expect(servers[0].filtered(by: "topic")?.tools.map(\.name) == ["find"])
        #expect(servers[0].filtered(by: "articles")?.tools.first?.parameters == ["topic (string) · required"])
        #expect(servers[0].filtered(by: "missing") == nil)
        let encoded = try JSONEncoder().encode(servers)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-value"))
    }
}
