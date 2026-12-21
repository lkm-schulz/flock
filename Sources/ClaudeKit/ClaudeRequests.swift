import AgentKit
import Foundation
import HerdrKit

/// Maps hook requests onto `AgentRequest`s and responses back onto `HookDecision`s. Pure.
///
/// Contract:
/// - Permission: an approval of subject `tool` (kind as in the conversation) with the options `allow` (allow once), one
///   `suggestion-<i>` per permission suggestion (allow always, titled by `PermissionSuggestion`) and `deny`, in that
///   order. The request item is the tool use id.
/// - Questions: one `Question` per question, id the question text (the key Claude Code expects in answers).
/// - Plan: options in menu order `acceptEdits`, `default`, `keepPlanning` (deny), `auto`, `bypassPermissions`.
/// - `decision` maps `choose` of an option above, `deny`, `answer` and `release` back; `deny` also dismisses a questions
///   request. Any other pairing throws `AgentError.invalidResponse`.
public enum ClaudeRequests {
    public static let allowOption = "allow"
    public static let denyOption = "deny"
    public static let keepPlanningOption = "keepPlanning"
    private static let suggestionPrefix = "suggestion-"
    private static let planModes: [(PermissionMode, String)] = [
        (.acceptEdits, "Approve and Accept Edits"), (.default, "Approve"),
    ]
    private static let morePlanModes: [(PermissionMode, String)] = [
        (.auto, "Approve in Auto Mode"), (.bypassPermissions, "Approve and Bypass Permissions"),
    ]

    public static func request(_ hook: HookRequest) -> AgentRequest {
        let session = AgentSessionID(kind: .claude, value: hook.sessionID.rawValue)
        let kind: AgentRequest.Kind = switch hook.kind {
        case let .permission(tool, summary, input):
            .approval(Approval(
                subject: .tool(
                    name: tool,
                    kind: ClaudeConversation.kind(ToolCall(id: hook.toolUseID ?? hook.id, name: tool, input: input, summary: summary)),
                    summary: summary, input: input
                ),
                options: [ApprovalOption(id: allowOption, label: "Allow", role: .allowOnce)]
                    + hook.permissionSuggestions.enumerated().map { index, suggestion in
                        ApprovalOption(
                            id: suggestionPrefix + String(index), label: PermissionSuggestion.title(for: suggestion),
                            role: .allowAlways
                        )
                    }
                    + [ApprovalOption(id: denyOption, label: "Deny", role: .deny)]
            ))
        case let .question(questions, _):
            .questions(questions.map { question in
                Question(
                    id: question.question, header: question.header, question: question.question,
                    options: question.options.map { Question.Option(label: $0.label, description: $0.description) },
                    multiSelect: question.multiSelect
                )
            })
        case let .plan(plan, _):
            .plan(
                markdown: plan,
                options: planModes.map { ApprovalOption(id: $0.0.rawValue, label: $0.1, role: .allowOnce) }
                    + [ApprovalOption(id: keepPlanningOption, label: "Keep Planning", role: .deny)]
                    + morePlanModes.map { ApprovalOption(id: $0.0.rawValue, label: $0.1, role: .allowOnce) }
            )
        }
        return AgentRequest(id: hook.id, session: session, created: hook.created, kind: kind, itemID: hook.toolUseID)
    }

    public static func decision(for response: RequestResponse, to hook: HookRequest) throws -> HookDecision {
        switch (response, hook.kind) {
        case (.release, _):
            return .release
        case let (.deny(message), _):
            return .deny(message: message)
        case let (.answer(answers), .question):
            return .answer(answers)
        case (.choose(allowOption), .permission):
            return .allow
        case let (.choose(option), .permission) where option.hasPrefix(suggestionPrefix):
            guard let index = Int(option.dropFirst(suggestionPrefix.count)), hook.permissionSuggestions.indices.contains(index)
            else { break }
            return .allowApplying([hook.permissionSuggestions[index]])
        case (.choose(denyOption), .permission):
            return .deny(message: "The user denied this in HerdrView.")
        case (.choose(keepPlanningOption), .plan):
            return .deny(message: "Keep planning.")
        case let (.choose(option), .plan):
            guard let mode = PermissionMode(rawValue: option) else { break }
            return .approvePlan(mode: mode)
        default:
            break
        }
        throw AgentError.invalidResponse("\(response) does not fit request \(hook.id)")
    }
}
