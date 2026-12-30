import AgentKit
import Foundation
import HerdrKit

/// Flock IDs identify displayed cards. Claude control IDs stay stable until a reply or cancellation.
enum ClaudeControlRequest: Sendable {
    case permission(ClaudePermission)
    case elicitation(id: String, prompt: MCPPrompt, card: AgentRequest)

    static func elicitation(id: String, request: JSONValue, session: String) -> Self? {
        let params: JSONValue = [
            "serverName": request["mcp_server_name"] ?? .null, "message": request["message"] ?? .null,
            "mode": request["mode"] ?? .null, "requestedSchema": request["requested_schema"] ?? .null,
            "url": request["url"] ?? .null, "elicitationId": request["elicitation_id"] ?? .null,
        ]
        guard let prompt = MCPPrompt(params) else { return nil }
        var card = AgentRequest(id: UUID().uuidString, session: .init(kind: .claude, value: session), created: .now, kind: prompt.kind)
        if case let .questions(fields) = card.kind {
            card.formCancellationID = "cancel"
            if let order = request["property_order"]?.arrayValue {
                let byID = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
                let ordered = order.compactMap { $0.stringValue.flatMap { byID[$0] } }
                if ordered.count == fields.count, Set(ordered.map(\.id)).count == fields.count {
                    card.kind = .questions(ordered)
                }
            }
        } else {
            card.requiresExplicitAnswer = true
        }
        return .elicitation(id: id, prompt: prompt, card: card)
    }

    var id: String {
        switch self {
        case let .permission(permission): permission.id
        case let .elicitation(id, _, _): id
        }
    }

    var card: AgentRequest {
        switch self {
        case let .permission(permission): permission.card
        case let .elicitation(_, _, card): card
        }
    }

    func reply(_ response: RequestResponse) throws -> JSONValue {
        switch self {
        case let .permission(permission): return try permission.reply(response)
        case let .elicitation(id, prompt, _): return Self.response(id: id, body: try prompt.reply(response))
        }
    }

    static func response(id: String, body: JSONValue) -> JSONValue {
        ["type": "control_response", "response": ["subtype": "success", "request_id": .string(id), "response": body]]
    }
}
