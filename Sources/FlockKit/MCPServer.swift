import Foundation

package struct MCPServer: Sendable, Identifiable, Equatable {
    package var id: String { name }
    package let name: String
    package let status: String
    package var transport: String?
    package var endpoint: String?
    package var scope: String?
    package var environment: [String] = []

    package var canManage: Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.contains(where: { $0.isNewline || $0.asciiValue == 0 })
    }

    package static func list(_ provider: Provider, directory: String) async throws -> [Self] {
        let arguments = ["mcp", "list"] + (provider == .codex ? ["--json"] : [])
        let output = try await AgentCLI.run(provider, arguments, directory: directory, timeout: 45)
        return try decode(output, provider: provider)
    }

    package static func decode(_ output: Data, provider: Provider) throws -> [Self] {
        if provider == .codex {
            return try JSONDecoder().decode([CodexEntry].self, from: output).map { $0.server }
        }
        let text = String(decoding: output, as: UTF8.self)
        if text.hasPrefix("No MCP servers configured") { return [] }
        var servers: [Self] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if provider == .claude {
                if line.hasPrefix("Checking MCP server health") { continue }
                guard let delimiter = line.range(of: ": "), line[delimiter.upperBound...].contains(" - ") else {
                    throw RuntimeError("Unrecognized MCP entry from Claude Code")
                }
                let description = line[delimiter.upperBound...].components(separatedBy: " - ").last ?? ""
                // CLI lines can contain tokens, command arguments, headers, and arbitrary error text.
                let status = ["Pending approval", "Not checked", "Failed to connect", "Needs authentication",
                              "Disabled", "Connected"].first { description.contains($0) }
                servers.append(Self(name: String(line[..<delimiter.lowerBound]), status: status ?? "Unknown"))
            } else if provider == .antigravity {
                let fields = line.split(whereSeparator: \.isWhitespace)
                if fields.starts(with: ["NAME", "TYPE", "STATUS"]) { continue }
                guard fields.count >= 3 else { throw RuntimeError("Unrecognized MCP entry from Antigravity") }
                let status = fields[2] == "enabled" ? "Enabled" : fields[2] == "disabled" ? "Disabled" : "Unknown"
                let transport = String(fields[1])
                let endpoint = fields.count > 3 ? destination(String(fields[3]), transport: transport) : nil
                servers.append(Self(name: String(fields[0]), status: status, transport: transport, endpoint: endpoint))
            }
        }
        guard !servers.isEmpty || (provider == .antigravity && text.hasPrefix("NAME") && text.split(whereSeparator: \.isNewline).count == 1),
              Set(servers.map(\.name)).count == servers.count else {
            throw RuntimeError("Unrecognized MCP list from \(provider.name)")
        }
        return servers
    }

    private static func destination(_ value: String?, transport: String?) -> String? {
        guard let value else { return nil }
        if transport == "stdio" { return URL(filePath: value).lastPathComponent }
        return URLComponents(string: value)?.host
    }

    package func claudeDetails(directory: String) async throws -> Self {
        guard canManage else { throw RuntimeError("Invalid MCP server name") }
        let data = try await AgentCLI.run(.claude, ["mcp", "get", name], directory: directory, timeout: 30)
        var server = self
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count > 1 else { continue }
            let value = fields[1].lowercased()
            if fields[0] == "Command:" || fields[0] == "URL:" {
                server.endpoint = Self.destination(String(fields[1]), transport: server.transport)
            }
            if fields[0] == "Scope:", ["local", "user", "project"].contains(value) { server.scope = value }
            if fields[0] == "Type:", ["http", "stdio", "sse", "ws"].contains(value) { server.transport = value }
        }
        return server
    }

    package func removeArguments(_ provider: Provider) throws -> [String] {
        guard canManage else { throw RuntimeError("Invalid MCP server name") }
        if provider == .claude {
            guard let scope else { throw RuntimeError("Unknown server scope") }
            return ["mcp", "remove", "--scope", scope, name]
        }
        return ["mcp", "remove", name]
    }

    private struct CodexEntry: Decodable {
        struct Transport: Decodable {
            let type: String
            let url: String?
            let command: String?
            let env: [String: String]?
            let env_vars: [String]?
            let bearer_token_env_var: String?
        }
        let name: String
        let enabled: Bool
        let auth_status: String?
        let transport: Transport

        var server: MCPServer {
            let status: String = switch auth_status {
            case "not_logged_in": "Sign in required"
            case "oauth": "OAuth"
            case "bearer_token": "Bearer token"
            default: "Configured"
            }
            var names = Set(transport.env_vars ?? [])
            if let env = transport.env { names.formUnion(env.keys) }
            if let token = transport.bearer_token_env_var { names.insert(token) }
            return MCPServer(name: name, status: enabled ? status : "Disabled", transport: transport.type,
                             endpoint: destination(transport.url ?? transport.command, transport: transport.type),
                             environment: names.sorted())
        }
    }
}

package struct MCPAddition: Sendable {
    package var name = ""
    package var http = true
    package var target = ""
    package var arguments = ""
    package var scope = "local"

    package init() {}

    package func command(_ provider: Provider, existing: [MCPServer]) throws -> [String] {
        guard name.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.-]*/) != nil else {
            throw RuntimeError("Enter a server name using letters, numbers, underscores, dots, or hyphens")
        }
        guard !existing.contains(where: { $0.name == name }) else { throw RuntimeError("Choose an unused server name") }
        guard !target.isEmpty, !target.hasPrefix("-"), !target.contains(where: \.isNewline),
              !target.utf8.contains(0), !arguments.utf8.contains(0) else { throw RuntimeError("Enter a URL or executable") }
        if http {
            guard let url = URLComponents(string: target), ["https", "http"].contains(url.scheme),
                  !(url.host ?? "").isEmpty, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw RuntimeError("Enter an HTTP or HTTPS URL without credentials, query, or fragment")
            }
        }
        let stdio = ["--", target] + arguments.split(whereSeparator: \.isNewline).map(String.init)
        let add = ["mcp", "add"]
        switch provider {
        case .claude:
            guard ["local", "project", "user"].contains(scope) else { throw RuntimeError("Unknown scope") }
            return add + ["--scope", scope, "--transport", http ? "http" : "stdio", name] + (http ? [target] : stdio)
        case .codex: return add + [name] + (http ? ["--url", target] : stdio)
        case .antigravity: return add + ["--type", http ? "http" : "stdio", name] + (http ? [target] : stdio)
        case .terminal: throw RuntimeError("MCP settings unavailable in Terminal")
        }
    }
}
