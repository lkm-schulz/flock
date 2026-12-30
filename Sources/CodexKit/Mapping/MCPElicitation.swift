import AgentKit
import HerdrKit

/// Codex adds persistent tool approvals to standard MCP prompts.
struct MCPElicitation: Sendable, Hashable {
    static let method = "mcpServer/elicitation/request"
    private let prompt: MCPPrompt
    let kind: AgentRequest.Kind
    let isToolApproval: Bool

    init?(_ params: JSONValue) {
        let meta = params["_meta"]
        if let kind = meta?["codex_approval_kind"], kind != "mcp_tool_call" { return nil }
        guard let prompt = MCPPrompt(params, tool: meta?["tool_name"]?.stringValue, metadata: meta ?? [:]) else { return nil }
        self.prompt = prompt
        guard meta?["codex_approval_kind"] == "mcp_tool_call", params["mode"] == "form",
              case var .approval(approval) = prompt.kind else {
            kind = prompt.kind
            isToolApproval = false
            return
        }
        isToolApproval = true
        approval.options.removeAll { $0.role != .allowOnce }
        if let persist = meta?["persist"] {
            let allowed = persist.arrayValue ?? [persist]
            if allowed.contains("session") {
                approval.options.append(.init(id: "session", label: "Allow for this session", role: .allowAlways))
            }
            if allowed.contains("always") {
                approval.options.append(.init(id: "always", label: "Always allow", role: .allowAlways))
            }
        }
        approval.options.append(.init(id: "cancel", label: "Cancel", role: .deny))
        kind = .approval(approval)
    }

    func reply(_ response: RequestResponse) throws -> JSONValue {
        if isToolApproval, case let .choose(optionID) = response {
            guard case let .approval(approval) = kind, approval.options.contains(where: { $0.id == optionID }) else {
                throw AgentError.invalidResponse("Choose an offered MCP response.")
            }
            if optionID == "cancel" { return ["action": "cancel", "_meta": ["codex_approval_cancellation_reason": "user"]] }
            if optionID == "session" || optionID == "always" {
                return ["action": "accept", "_meta": ["persist": .string(optionID)]]
            }
        }
        return try prompt.reply(response)
    }
}
