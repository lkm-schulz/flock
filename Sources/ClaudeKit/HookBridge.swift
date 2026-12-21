import Foundation
import HerdrKit
import HookBridgeKit

/// A dialog a Claude Code session handed to the app through `hooks/herdr-view-hook.py` (`PermissionRequest` hook).
/// The terminal shows the same dialog in parallel; whichever side answers first wins.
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
    /// Process ID of the hook holding the dialog; nil for requests not written by a hook process.
    public var pid: Int32?

    public init(
        id: String, sessionID: ClaudeSessionID, created: Date, kind: Kind, toolUseID: String? = nil,
        permissionSuggestions: [JSONValue] = [], pid: Int32? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.created = created
        self.kind = kind
        self.toolUseID = toolUseID
        self.permissionSuggestions = permissionSuggestions
        self.pid = pid
    }

    /// Decodes a `requests/<id>.json` file `{id, created, pid, hook, tool_use_id?}`; nil for other hook events or
    /// malformed files.
    public init?(requestFile json: JSONValue) {
        guard let id = json["id"]?.stringValue, let hook = json["hook"],
              let session = hook["session_id"]?.stringValue,
              hook["hook_event_name"]?.stringValue == "PermissionRequest" else { return nil }
        let tool = hook["tool_name"]?.stringValue ?? "tool"
        let input = hook["tool_input"] ?? .object([:])
        self.id = id
        sessionID = ClaudeSessionID(rawValue: session)
        created = Date(timeIntervalSince1970: json["created"]?.doubleValue ?? Date().timeIntervalSince1970)
        toolUseID = json["tool_use_id"]?.stringValue
        pid = json["pid"]?.intValue.flatMap { Int32(exactly: $0) }
        permissionSuggestions = hook["permission_suggestions"]?.arrayValue ?? []
        switch tool {
        case "AskUserQuestion":
            let questions = (input["questions"]?.arrayValue ?? []).map { q in
                Question(
                    question: q["question"]?.stringValue ?? "", header: q["header"]?.stringValue ?? "",
                    options: (q["options"]?.arrayValue ?? []).compactMap { option in
                        option["label"]?.stringValue.map { Question.Option(label: $0, description: option["description"]?.stringValue) }
                    },
                    multiSelect: q["multiSelect"]?.boolValue ?? false
                )
            }
            kind = .question(questions, input: input)
        case "ExitPlanMode":
            kind = .plan(input["plan"]?.stringValue ?? "", input: input)
        default:
            kind = .permission(tool: tool, summary: TranscriptParser.toolSummary(input), input: input)
        }
    }
}

/// The app answer to a `HookRequest`. Output shapes verified live with Claude Code 2.1.326 (docs/decisions.md).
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

/// Pending hook dialogs and their answers.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `requests()` returns a new stream per call. Each element is the complete list of unanswered requests across all
///   sessions, sorted by `created`; the first element is the current list. Elements repeat only on change.
/// - While at least one `requests()` stream is consumed, the implementation signals liveness to the hooks; with no
///   consumer, hooks time out and fall back to the terminal dialog.
/// - `respond(to:with:)` delivers the decision exactly once. After it returns the request is gone from later elements.
///   Throws `ClaudeError.requestGone` when the request was already answered or withdrawn, `invalidResponse` when the
///   decision does not fit the request kind, `io` when the answer cannot be written.
/// - A request leaves the list once its hook exits (dialog answered or cancelled in the terminal, hook killed); no
///   caller-side staleness tracking is needed.
/// - `problems()` returns a new stream per call. The first element is the current problem, later elements each change;
///   nil means the bridge works. While a problem is set, hooks see no liveness and fall back to the terminal dialog.
public protocol HookBridge: Sendable {
    func requests() -> AsyncStream<[HookRequest]>
    func respond(to request: HookRequest, with decision: HookDecision) async throws
    func problems() -> AsyncStream<ClaudeError?>
}

/// `HookBridge` over the files in `BridgeDirectory` (protocol in `hooks/herdr-view-hook.py`), on the agent-neutral
/// `FileRequestBridge`: heartbeat, scans, dead-hook cleanup and problems follow its contract. Request files that are
/// no `PermissionRequest` are skipped.
public struct FileHookBridge: HookBridge {
    public let directory: URL
    private let bridge: FileRequestBridge

    public init(directory: URL = BridgeDirectory.url) {
        self.directory = directory
        bridge = FileRequestBridge(directory: directory)
    }

    public func problems() -> AsyncStream<ClaudeError?> {
        let problems = bridge.problems()
        return AsyncStream { continuation in
            let task = Task {
                for await problem in problems { continuation.yield(problem.map(Self.claudeError)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func requests() -> AsyncStream<[HookRequest]> {
        let files = bridge.requests()
        return AsyncStream { continuation in
            let task = Task {
                var last: [HookRequest]?
                for await list in files {
                    let current = list.compactMap { HookRequest(requestFile: $0.body) }
                    if current != last {
                        continuation.yield(current)
                        last = current
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func respond(to request: HookRequest, with decision: HookDecision) async throws {
        let output = try decision.hookOutput(for: request.kind)
        do throws(BridgeError) {
            try bridge.respond(to: request.id, with: output)
        } catch {
            throw Self.claudeError(error)
        }
    }

    private static func claudeError(_ error: BridgeError) -> ClaudeError {
        switch error {
        case let .io(path, reason): .io(path: path, reason: reason)
        case let .requestGone(id): .requestGone(id: id)
        }
    }
}
