import Foundation
import HerdrKit

// The status response can include authentication headers, secrets in URLs, and command arguments.
// Only forward public catalog fields to the settings window.
package struct SessionMCPServer: Codable, Sendable {
    package let name: String
    package let status: String
    package let tools: [Tool]

    package struct Tool: Codable, Sendable {
        package let name: String
        package let description: String?
        package let parameters: [String]

        init(_ value: JSONValue, fallback: String? = nil) throws {
            guard let name = value["name"]?.stringValue ?? fallback else {
                throw RuntimeError("Missing MCP tool name")
            }
            self.name = name
            description = value["description"]?.stringValue
            let schema = value["inputSchema"]
            let required = Set(schema?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            parameters = (schema?["properties"]?.objectValue ?? [:]).map { key, property in
                var label = key
                if let type = property["type"]?.stringValue { label += " (\(type))" }
                if required.contains(key) { label += " · required" }
                return label
            }.sorted()
        }

        func matches(_ query: String) -> Bool {
            name.localizedCaseInsensitiveContains(query)
                || description?.localizedCaseInsensitiveContains(query) == true
                || parameters.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    package func filtered(by query: String) -> Self? {
        guard !query.isEmpty, !name.localizedCaseInsensitiveContains(query) else { return self }
        let matches = tools.filter { $0.matches(query) }
        return matches.isEmpty ? nil : Self(name: name, status: status, tools: matches)
    }

    static func claude(_ reply: JSONValue) throws -> [Self] {
        guard let servers = reply["mcpServers"]?.arrayValue else { throw RuntimeError("Missing Claude MCP status") }
        return try servers.map { server in
            let tools = try (server["tools"]?.arrayValue ?? []).map { try Tool($0) }
            return try parse(server, status: server["status"]?.stringValue, tools: tools)
        }.sorted { $0.name < $1.name }
    }

    static func codex(_ servers: [JSONValue]) throws -> [Self] {
        try servers.map { server in
            let tools = try (server["tools"]?.objectValue ?? [:]).map { try Tool($1, fallback: $0) }
            return try parse(server, status: server["runtimeStatus"]?.stringValue, tools: tools)
        }.sorted { $0.name < $1.name }
    }

    private static func parse(_ server: JSONValue, status: String?, tools: [Tool]) throws -> Self {
        guard let name = server["name"]?.stringValue else { throw RuntimeError("Missing MCP server name") }
        let state: String = switch status {
        case "connected": "Connected"
        case "authenticationRequired", "needs-auth": "Sign in required"
        case "failed": "Connection failed"
        case "disabled": "Disabled"
        case "cancelled": "Canceled"
        case "notStarted": "Not started"
        case "starting", "pending": "Connecting…"
        default: "Status unavailable"
        }
        var labels = [state]
        if server["authStatus"]?.stringValue == "notLoggedIn", status != "authenticationRequired" {
            labels.append("Sign in required")
        }
        if server["toolsError"]?.stringValue != nil { labels.append("Tools unavailable") }
        return Self(name: name, status: labels.joined(separator: " · "), tools: tools.sorted { $0.name < $1.name })
    }
}
