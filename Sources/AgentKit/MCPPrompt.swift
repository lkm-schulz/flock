import Foundation
import HerdrKit

/// An empty form asks for consent. Populated forms require typed content, never a bare acceptance.
package struct MCPPrompt: Sendable, Hashable {
    package let kind: AgentRequest.Kind
    private let form: ElicitationForm?

    package init?(_ params: JSONValue, tool: String? = nil, metadata: JSONValue = [:]) {
        guard let server = params["serverName"]?.stringValue, !server.isEmpty,
              let message = params["message"]?.stringValue, !message.isEmpty else { return nil }
        var destination: URL?
        switch params["mode"] {
        case "form":
            guard let schema = params["requestedSchema"], schema["type"] == "object",
                  let keys = schema.objectValue?.keys, Set(keys).isSubset(of: ["$schema", "type", "properties", "required"]),
                  let properties = schema["properties"]?.objectValue else { return nil }
            if !properties.isEmpty {
                guard let fields = ElicitationForm(params, server: server) else { return nil }
                self.form = fields
                kind = .questions(fields.questions)
                return
            }
            guard schema["required"] == nil || schema["required"] == .null || schema["required"] == [] else { return nil }
        case "url":
            guard let raw = params["url"]?.stringValue, let url = URL(string: raw, encodingInvalidCharacters: false),
                  url.scheme?.lowercased() == "https", url.host()?.isEmpty == false,
                  url.user == nil, url.password == nil, params["elicitationId"]?.stringValue?.isEmpty == false else { return nil }
            destination = url
        default: return nil
        }
        let name = [server, tool].compactMap { $0 }.joined(separator: " · ")
        var approval = Approval(
            subject: .tool(name: name, kind: .mcp(server: server, tool: tool ?? ""), summary: message, input: metadata),
            options: [
                .init(id: "accept", label: destination == nil ? "Allow once" : "Open in Browser", role: .allowOnce),
                .init(id: "decline", label: "Decline", role: .deny),
                .init(id: "cancel", label: "Cancel", role: .cancel),
            ]
        )
        approval.destination = destination
        kind = .approval(approval)
        form = nil
    }

    package func reply(_ response: RequestResponse) throws -> JSONValue {
        switch response {
        case .deny: return ["action": "decline"]
        case let .answer(values):
            guard let form else { break }
            return try form.response(values)
        case .choose(optionID: "cancel"): return ["action": "cancel"]
        case let .choose(optionID):
            guard case let .approval(approval) = kind, approval.options.contains(where: { $0.id == optionID }) else { break }
            return ["action": .string(optionID)]
        case .release: break
        }
        throw AgentError.invalidResponse("Choose an offered MCP response.")
    }
}
