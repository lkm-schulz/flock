import AgentKit
import Foundation
import HerdrKit

/// A server request of the app-server waiting for the user.
struct PendingRequest: Sendable, Hashable {
    var connectionID: UUID?
    var rpcID: JSONValue
    var method: String
    var turnID: String?
    var request: AgentRequest
    /// Permissions the agent asked for; granted unchanged on approval.
    var permissions: JSONValue?
    /// True when the params were unreadable: the card offers only Deny, which `reply` sends as the decline of the method.
    var unreadable = false
    var elicitation: MCPElicitation?

    /// The request asks for an approval, not for answers to questions.
    var isApproval: Bool {
        if method == MCPElicitation.method { return elicitation?.isToolApproval == true }
        return method != "item/tool/requestUserInput"
    }
}

/// Maps app-server requests to `AgentRequest`s and responses back to replies. Pure.
///
/// Contract:
/// - `request` returns nil only for methods outside `CodexClient.handledRequests`.
///   Unreadable params of a handled method still give a request (marked `unreadable`, only Deny), so every request reaches the user.
/// - Approval option ids are the JSON text of the Codex decision, so `reply` sends back exactly what Codex offered.
/// - `reply` throws `AgentError.invalidResponse` for a response that does not fit the request kind.
enum RequestMapper {
    /// Decisions of file change approvals, which carry no `availableDecisions`, and of older command approvals.
    static let defaultDecisions: [JSONValue] = ["accept", "acceptForSession", "decline", "cancel"]

    static func requestID(_ rpcID: JSONValue) -> String {
        switch rpcID {
        case let .int(value): "codex:\(value)"
        case let .string(value): "codex:\(value)"
        default: "codex:\((try? rpcID.data()).map { String(decoding: $0, as: UTF8.self) } ?? "")"
        }
    }

    static func request(
        id rpcID: JSONValue, method: String, params: JSONValue, session: AgentSessionID,
        item: (String) -> ConversationItem?, now: Date
    ) -> PendingRequest? {
        let itemID = params["itemId"]?.stringValue
        let created = params["startedAtMs"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? now
        let reason = params["reason"]?.stringValue
        let kind: AgentRequest.Kind
        var permissions: JSONValue?
        switch method {
        case MCPElicitation.method:
            guard let elicitation = MCPElicitation(params) else {
                return unreadable(id: rpcID, method: method, params: params, session: session, created: created, itemID: itemID)
            }
            var request = AgentRequest(id: requestID(rpcID), session: session, created: created, kind: elicitation.kind)
            if case .questions = request.kind { request.formCancellationID = "cancel" }
            return PendingRequest(
                rpcID: rpcID, method: method, turnID: params["turnId"]?.stringValue, request: request,
                permissions: nil, elicitation: elicitation
            )
        case "item/commandExecution/requestApproval":
            let decisions = params["availableDecisions"]?.arrayValue ?? defaultDecisions
            let subject: Approval.Subject
            if let command = params["command"]?.stringValue {
                subject = .command(CommandRun(command: command, cwd: params["cwd"]?.stringValue))
            } else if let network = params["networkApprovalContext"], let host = network["host"]?.stringValue {
                // Managed-network approvals carry no command (`command` is nullable in the 0.167.0 schema).
                let scheme = network["protocol"]?.stringValue.map { "\($0) " } ?? ""
                subject = .tool(name: "Network access", kind: .other, summary: "\(scheme)access to \(host)", input: network)
            } else {
                return unreadable(id: rpcID, method: method, params: params, session: session, created: created, itemID: itemID)
            }
            kind = .approval(Approval(subject: subject, reason: reason, options: decisions.compactMap(option)))
        case "item/fileChange/requestApproval":
            var changes: [FileChange] = []
            if let itemID, case let .tool(tool)? = item(itemID)?.content, case let .edit(files) = tool.kind { changes = files }
            if changes.isEmpty, let root = params["grantRoot"]?.stringValue { changes = [FileChange(path: root)] }
            kind = .approval(Approval(subject: .fileChange(changes), reason: reason, options: defaultDecisions.compactMap(option)))
        case "item/permissions/requestApproval":
            guard let requested = params["permissions"], requested != .null else {
                return unreadable(id: rpcID, method: method, params: params, session: session, created: created, itemID: itemID)
            }
            permissions = requested
            let summary = permissionSummary(requested)
            kind = .approval(Approval(
                subject: .tool(name: "Permissions", kind: .other, summary: summary, input: requested), reason: reason,
                options: [
                    ApprovalOption(id: "turn", label: "Allow for this turn", role: .allowOnce),
                    ApprovalOption(id: "session", label: "Allow for this session", role: .allowAlways),
                    ApprovalOption(id: "deny", label: "Deny", role: .deny),
                ]
            ))
        case "item/tool/requestUserInput":
            let questions = params["questions"]?.arrayValue?.compactMap(question) ?? []
            guard !questions.isEmpty else {
                return unreadable(id: rpcID, method: method, params: params, session: session, created: created, itemID: itemID)
            }
            kind = .questions(questions)
        default:
            return nil
        }
        return PendingRequest(
            rpcID: rpcID, method: method, turnID: params["turnId"]?.stringValue,
            request: AgentRequest(id: requestID(rpcID), session: session, created: created, kind: kind, itemID: itemID),
            permissions: permissions
        )
    }

    /// A request Flock cannot render: shown as an approval whose only option is Deny, so it is never left unanswered.
    private static func unreadable(
        id rpcID: JSONValue, method: String, params: JSONValue, session: AgentSessionID, created: Date, itemID: String?
    ) -> PendingRequest {
        let approval = Approval(
            subject: .tool(
                name: method, kind: .other,
                summary: "Flock can’t show this request in full. Deny it here or answer in Codex.", input: params
            ),
            reason: params["reason"]?.stringValue,
            options: [ApprovalOption(id: "deny", label: "Deny", role: .deny)]
        )
        return PendingRequest(
            rpcID: rpcID, method: method, turnID: params["turnId"]?.stringValue,
            request: AgentRequest(id: requestID(rpcID), session: session, created: created, kind: .approval(approval), itemID: itemID),
            permissions: nil, unreadable: true
        )
    }

    static func reply(to pending: PendingRequest, with response: RequestResponse) throws -> JSONValue {
        if pending.unreadable {
            switch response {
            case .deny, .choose(optionID: "deny"): return declined(pending.method)
            default: throw AgentError.invalidResponse("Flock can only deny this request. Answer in Codex.")
            }
        }
        if let elicitation = pending.elicitation { return try elicitation.reply(response) }
        switch (pending.method, response) {
        case ("item/permissions/requestApproval", let .choose(optionID)):
            if optionID == "deny" { return ["permissions": .object([:]), "scope": "turn"] }
            guard optionID == "turn" || optionID == "session" else { throw AgentError.invalidResponse("unknown option \(optionID)") }
            return ["permissions": pending.permissions ?? .object([:]), "scope": .string(optionID)]
        case ("item/permissions/requestApproval", .deny):
            return ["permissions": .object([:]), "scope": "turn"]
        case ("item/tool/requestUserInput", let .answer(answers)):
            return ["answers": .object(answers.mapValues { ["answers": .array($0.map(JSONValue.string))] })]
        case ("item/tool/requestUserInput", .deny):
            // Codex has no way to dismiss a question; no answer lets the agent continue without one.
            return ["answers": .object([:])]
        case ("item/tool/requestUserInput", _):
            throw AgentError.invalidResponse("questions take answers")
        case (_, let .choose(optionID)):
            guard let decision = try? JSONValue.parse(Data(optionID.utf8)) else {
                throw AgentError.invalidResponse("unknown option \(optionID)")
            }
            return ["decision": decision]
        case (_, .deny):
            return ["decision": "decline"]
        case (_, .answer):
            throw AgentError.invalidResponse("an approval takes an option")
        case (_, .release):
            throw AgentError.invalidResponse("Codex requests cannot be released to the terminal")
        }
    }

    /// The reply that refuses a request of `method` without granting anything.
    private static func declined(_ method: String) -> JSONValue {
        switch method {
        case MCPElicitation.method: ["action": "decline"]
        case "item/permissions/requestApproval": ["permissions": .object([:]), "scope": "turn"]
        case "item/tool/requestUserInput": ["answers": .object([:])]
        default: ["decision": "decline"]
        }
    }

    private static func option(_ decision: JSONValue) -> ApprovalOption? {
        guard let id = (try? decision.data()).map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
        switch decision {
        case "accept": return ApprovalOption(id: id, label: "Allow once", role: .allowOnce)
        case "acceptForSession": return ApprovalOption(id: id, label: "Allow for this session", role: .allowAlways)
        case "decline": return ApprovalOption(id: id, label: "Deny", role: .deny)
        case "cancel": return ApprovalOption(id: id, label: "Deny and stop", role: .cancel)
        default: break
        }
        if let amendment = decision["acceptWithExecpolicyAmendment"]?["execpolicy_amendment"]?.arrayValue {
            let prefix = amendment.compactMap(\.stringValue).joined(separator: " ")
            return ApprovalOption(id: id, label: "Always allow commands starting with \(prefix)", role: .allowAlways)
        }
        if let amendment = decision["applyNetworkPolicyAmendment"] {
            let host = amendment["network_policy_amendment"]?["host"]?.stringValue
            let action = amendment["network_policy_amendment"]?["action"]?.stringValue
            let label = action == "deny" ? "Always deny \(host ?? "this host")" : "Always allow \(host ?? "this host")"
            return ApprovalOption(id: id, label: label, role: action == "deny" ? .deny : .allowAlways)
        }
        return ApprovalOption(id: id, label: ItemMapper.oneLine(decision), role: .allowOnce)
    }

    private static func question(_ value: JSONValue) -> Question? {
        guard let id = value["id"]?.stringValue, let text = value["question"]?.stringValue else { return nil }
        let options = value["options"]?.arrayValue?.compactMap { option -> Question.Option? in
            option["label"]?.stringValue.map { Question.Option(label: $0, description: option["description"]?.stringValue) }
        } ?? []
        return Question(
            id: id, header: value["header"]?.stringValue ?? "", question: text, options: options,
            allowsOther: value["isOther"]?.boolValue ?? options.isEmpty, isSecret: value["isSecret"]?.boolValue ?? false
        )
    }

    private static func permissionSummary(_ permissions: JSONValue) -> String {
        var parts: [String] = []
        if let network = permissions["network"], network != .null { parts.append("network access") }
        if let files = permissions["fileSystem"], files != .null {
            let paths = (files["write"]?.arrayValue ?? []) + (files["read"]?.arrayValue ?? [])
            let names = paths.compactMap(\.stringValue)
            parts.append(names.isEmpty ? "file system access" : "access to \(names.joined(separator: ", "))")
        }
        return parts.isEmpty ? "additional permissions" : parts.joined(separator: " and ")
    }
}
