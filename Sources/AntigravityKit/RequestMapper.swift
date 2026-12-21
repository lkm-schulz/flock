import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit

/// Maps request files of `hooks/herdr-view-agy-hook.py` to `AgentRequest` and app answers to hook output. Pure.
///
/// Hook output (docs `antigravity.google/docs/hooks.md`; all decisions verified live with agy 1.5.24, see
/// `docs/research/antigravity.md`):
/// - `{"decision": "auto_approve"}` runs the call without the terminal dialog; explicit deny rules of the user still win.
/// - `{"decision": "deny", "reason": ...}` blocks the call; the model reads the reason.
/// - `{"decision": "ask"}` shows the terminal dialog for a call the CLI policy asks about: the release answer.
///   Every request reaching the app is such a call, since the hook forwards only those.
///   `allow` would hand the call to the CLI policy live, but the builtin `hooks.md` of agy 1.5.24 describes `allow` as
///   "automatically allow"; under that reading `allow` would run a released call silently.
enum RequestMapper {
    static let allowOption = "allow"
    static let denyOption = "deny"
    static let release: JSONValue = .object(["decision": .string("ask")])

    /// Nil for a request file without hook input or conversation id.
    static func request(_ file: BridgeRequest) -> AgentRequest? {
        guard let hook = file.body["hook"], let conversation = hook["conversationId"]?.stringValue,
              !conversation.isEmpty else { return nil }
        let call = ToolCall(name: hook["toolCall"]?["name"]?.stringValue ?? "tool", args: hook["toolCall"]?["args"])
        let subject: Approval.Subject = switch call.kind {
        case let .command(run): .command(run)
        case let .edit(changes): .fileChange(changes)
        default: .tool(name: call.name, kind: call.kind, summary: call.summary, input: call.args)
        }
        return AgentRequest(
            id: file.id, session: AgentSessionID(kind: .antigravity, value: conversation), created: file.created,
            kind: .approval(Approval(subject: subject, options: [
                ApprovalOption(id: allowOption, label: "Allow", role: .allowOnce),
                ApprovalOption(id: denyOption, label: "Deny", role: .deny),
            ])),
            itemID: hook["stepIdx"]?.intValue.map(TranscriptParser.toolItemID(step:))
        )
    }

    /// Hook output for `response`. Throws `AgentError.invalidResponse` for answers an approval cannot take.
    static func output(for response: RequestResponse) throws -> JSONValue {
        switch response {
        case .choose(allowOption): .object(["decision": .string("auto_approve")])
        case .choose(denyOption): deny("The user denied this tool call in HerdrView.")
        case let .deny(message): deny(message.isEmpty ? "The user denied this tool call in HerdrView." : message)
        case .release: release
        case let .choose(option): throw AgentError.invalidResponse("Unknown option \(option)")
        case .answer: throw AgentError.invalidResponse("An approval takes no answers")
        }
    }

    private static func deny(_ reason: String) -> JSONValue {
        .object(["decision": .string("deny"), "reason": .string(reason)])
    }
}
