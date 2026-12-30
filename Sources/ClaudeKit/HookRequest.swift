import Foundation
import HerdrKit

/// A dialog of a Claude Code session: a tool permission, questions, or a plan to approve.
public struct HookRequest: Identifiable, Sendable, Hashable {
    public struct Question: Sendable, Hashable {
        public struct Option: Sendable, Hashable {
            public var label: String
            public var description: String?

            public init(label: String, description: String? = nil) {
                self.label = label
                self.description = description
            }
        }

        public var question: String
        public var header: String
        public var options: [Option]
        public var multiSelect: Bool

        public init(question: String, header: String = "", options: [Option] = [], multiSelect: Bool = false) {
            self.question = question
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    public enum Kind: Sendable, Hashable {
        /// Tool permission; `summary` is one line, `input` the full tool input.
        case permission(tool: String, summary: String, input: JSONValue)
        /// `AskUserQuestion`; `input` is kept because the answer is sent back as `updatedInput`.
        case question([Question], input: JSONValue)
        /// `ExitPlanMode`: the plan as Markdown; `input["planFilePath"]` names the plan file.
        case plan(String, input: JSONValue)
    }

    public var id: String
    public var sessionID: ClaudeSessionID
    public var created: Date
    public var kind: Kind
    /// `tool_use.id` of the call in the transcript; nil until the hook found the call (usually within 200 ms).
    public var toolUseID: String?
    /// `permission_suggestions` of the hook input: the permission updates the terminal offers as "Yes, and ..." options,
    /// e.g. `{"type":"setMode","mode":"acceptEdits","destination":"session"}`. Pass one to `HookDecision.allowApplying`.
    public var permissionSuggestions: [JSONValue]

    public init(
        id: String, sessionID: ClaudeSessionID, created: Date, kind: Kind, toolUseID: String? = nil,
        permissionSuggestions: [JSONValue] = []
    ) {
        self.id = id
        self.sessionID = sessionID
        self.created = created
        self.kind = kind
        self.toolUseID = toolUseID
        self.permissionSuggestions = permissionSuggestions
    }
}

/// The app answer to a `HookRequest`. Output shapes verified live with Claude Code 2.1.326 (docs/design-rationale.md).
public enum HookDecision: Sendable, Hashable {
    /// Allows the call unchanged. For a plan, Claude Code then continues in `acceptEdits`.
    case allow
    /// Allows the call and applies permission updates, usually entries of `HookRequest.permissionSuggestions`.
    case allowApplying([JSONValue])
    /// `message` reaches Claude as the tool result, so it reads as a reply from the tool rather than from the user.
    case deny(message: String)
    /// Answers to an `AskUserQuestion`: question text to chosen labels, joined with ", " for multi-select.
    /// Free text ("Other" in the terminal) is passed as a label of its own.
    case answer([String: [String]])
    /// Approves a plan and switches to `mode` (`acceptEdits`, `auto`, `bypassPermissions` or `default`).
    case approvePlan(mode: PermissionMode)
    /// No decision: the hook exits and the terminal dialog stays authoritative.
    case release

    /// Hook stdout JSON for this decision. Throws `ClaudeError.invalidResponse` when the decision does not fit the kind.
    public func hookOutput(for kind: HookRequest.Kind) throws -> JSONValue {
        func decision(_ body: JSONValue) -> JSONValue {
            ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": body]]
        }
        // Claude Code ignores an `allow` without `updatedInput` for ExitPlanMode and keeps the terminal dialog open, so
        // every `allow` repeats the input.
        func allow(_ input: JSONValue, permissions: [JSONValue] = []) -> JSONValue {
            var body: [String: JSONValue] = ["behavior": "allow", "updatedInput": input]
            if !permissions.isEmpty { body["updatedPermissions"] = .array(permissions) }
            return decision(.object(body))
        }
        switch (self, kind) {
        case (.release, _):
            return .object([:])
        case let (.allow, .permission(_, _, input)), let (.allow, .plan(_, input)):
            return allow(input)
        case let (.allowApplying(permissions), .permission(_, _, input)):
            return allow(input, permissions: permissions)
        case let (.deny(message), _):
            return decision(["behavior": "deny", "message": .string(message)])
        case let (.answer(answers), .question(_, input)):
            var updated = input.objectValue ?? [:]
            updated["answers"] = .object(answers.mapValues { .string($0.joined(separator: ", ")) })
            return decision(["behavior": "allow", "updatedInput": .object(updated)])
        case let (.approvePlan(mode), .plan(_, input)):
            return allow(input, permissions: [["type": "setMode", "mode": .string(mode.rawValue), "destination": "session"]])
        default:
            throw ClaudeError.invalidResponse("\(self) does not answer \(kind)")
        }
    }
}
