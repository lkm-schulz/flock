import Foundation
import HerdrKit

// Hand-written Codable for the subset of the app-server v2 protocol CodexKit uses (Codex CLI 0.167.0,
// `codex app-server generate-json-schema --experimental`; unchanged for this subset up to 0.174.0 apart from added
// optional fields). Unknown fields are ignored; unknown item types decode as `WireItem.unknown`.

struct WireThread: Decodable, Sendable, Hashable {
    var id: String
    var cwd: String?
    var path: String?
    var status: WireThreadStatus?
    /// Thread that spawned this subagent thread (multi-agent v2); nil for a user thread.
    var parentThreadId: String?
    var name: String?
    /// Configured model and effort while loaded, else the latest persisted ones.
    var model: String?
    var modelProvider: String?
    var reasoningEffort: String?
    /// Name the daemon gives a subagent thread (`Faraday`); nil for a user thread.
    var agentNickname: String?
    /// Agent type a subagent was spawned with (`spawn_agent` `agent_type`); nil when none was given.
    var agentRole: String?
}

struct WireThreadStatus: Decodable, Sendable, Hashable {
    /// `idle`, `active`, `notLoaded`, `systemError`.
    var type: String
    var activeFlags: [String]?
}

struct WireTurn: Decodable, Sendable, Hashable {
    var id: String
    /// `inProgress`, `completed`, `interrupted`, `failed`.
    var status: String
    /// Turn of the root thread this turn serves: its own id on a root thread, the spawning root turn on a subagent
    /// thread (0.177.4).
    var rootTurnId: String?
    var error: WireTurnError?
    /// Unix seconds.
    var startedAt: Double?
    var completedAt: Double?
    var durationMs: Int?
    var items: [WireItem]?
}

struct WireTurnError: Decodable, Sendable, Hashable {
    var message: String
    var additionalDetails: String?
    var codexErrorInfo: JSONValue?
}

enum WireUserInput: Decodable, Sendable, Hashable {
    case text(String)
    case image(url: String)
    case localImage(path: String)
    case audio(path: String?)
    case other(String)

    private enum Keys: String, CodingKey { case type, text, url, path, imageURL = "image_url" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text": self = try .text(container.decode(String.self, forKey: .text))
        case "image":
            let url = try container.decodeIfPresent(String.self, forKey: .url) ?? container.decode(String.self, forKey: .imageURL)
            self = .image(url: url)
        case "audio": self = .audio(path: nil)
        case "localAudio", "local_audio": self = try .audio(path: container.decode(String.self, forKey: .path))
        case "localImage", "local_image": self = try .localImage(path: container.decode(String.self, forKey: .path))
        default: self = .other(type)
        }
    }
}

struct WireCommandAction: Decodable, Sendable, Hashable {
    /// `read`, `listFiles`, `search`, `unknown`.
    var type: String
    var command: String?
    var name: String?
    var path: String?
    var query: String?
}

struct WireFileUpdate: Decodable, Sendable, Hashable {
    struct Kind: Decodable, Sendable, Hashable {
        /// `add`, `delete`, `update`.
        var type: String
        var move_path: String?
    }

    var path: String
    var kind: Kind
    var diff: String?
}

struct WireCollabAgentState: Decodable, Sendable, Hashable {
    var status: String
    var message: String?
}

/// One `subAgentActivity` item (multi-agent v2): the thread started the subagent at `path`, messaged it, interrupted
/// it, or the subagent ended a turn (`completed`, item id `subagent-completed-<child turn id>`).
struct WireSubagentActivity: Sendable, Hashable {
    enum Kind: String, Sendable, Hashable {
        case started, interacted, interrupted, completed
    }

    var kind: Kind
    var threadID: String
    /// `/root/worker_one`; the last component is the `task_name` of the spawn.
    var path: String
    /// Resolved at the start; nil on the other kinds.
    var model: String?
    var effort: String?
}

/// One question of an async question message (`request_user_input_async`); `options` nil for free text only.
struct WireAsyncQuestion: Decodable, Sendable, Hashable {
    var title: String
    var options: [String]?
}

/// A thread item (`ThreadItem`). Timestamps are Unix milliseconds.
struct WireItem: Decodable, Sendable, Hashable {
    enum Body: Sendable, Hashable {
        case userMessage(clientID: String?, content: [WireUserInput])
        /// `phase`: `commentary`, `partial_answer`, `final_answer`, or nil where the model declares none.
        /// `questions` only for an async question (`delivery` `async`, tool `request_user_input_async`).
        case agentMessage(text: String, phase: String?, questions: [WireAsyncQuestion]?)
        case reasoning(summary: [String], content: [String])
        case plan(text: String)
        case commandExecution(Command)
        case fileChange(changes: [WireFileUpdate], status: String)
        case mcpToolCall(Mcp)
        case dynamicToolCall(Dynamic)
        case webSearch(query: String, action: JSONValue?)
        case collabAgentToolCall(Collab)
        /// An activity `kind` this decoder does not know decodes as `.unknown`.
        case subAgentActivity(WireSubagentActivity)
        case contextCompaction
        case imageView(path: String)
        case imageGeneration(status: String, revisedPrompt: String?, savedPath: String?)
        /// `review` names the target on entry (`current changes`) and holds the review text on exit.
        case reviewMode(entered: Bool, review: String)
        /// Prompt text a hook added, one entry per fragment.
        case hookPrompt(texts: [String])
        case sleep(durationMs: Int?)
        /// Output of a function call without an item of its own; text parts joined.
        case functionCallOutput(name: String, namespace: String?, output: String)
        /// Item type this decoder does not know; shown as a generic tool.
        case unknown(type: String, raw: JSONValue)
    }

    struct Command: Sendable, Hashable {
        var command: String
        var cwd: String?
        var status: String
        var commandActions: [WireCommandAction]
        var aggregatedOutput: String?
        var exitCode: Int?
        var durationMs: Int?
        var source: String?
        /// Unified-exec process of the command (`thread/backgroundTerminals/*`); set for commands Codex runs as such.
        var processId: String?
    }

    struct Mcp: Sendable, Hashable {
        var server: String
        var tool: String
        var status: String
        var arguments: JSONValue
        var result: JSONValue?
        var errorMessage: String?
    }

    struct Dynamic: Sendable, Hashable {
        var tool: String
        var namespace: String?
        var arguments: JSONValue
        /// `inProgress`, `completed`, `failed`.
        var status: String
        /// Text parts of `contentItems`, joined; nil without text parts.
        var output: String?
        var success: Bool?
    }

    struct Collab: Sendable, Hashable {
        /// `spawnAgent`, `sendInput`, `wait`, `closeAgent`, ...
        var tool: String
        var status: String
        var prompt: String?
        var model: String?
        var receiverThreadIDs: [String]
        var agentsStates: [String: WireCollabAgentState]
    }

    var id: String
    var body: Body
    var startedAtMs: Double?
    var completedAtMs: Double?

    var type: String {
        switch body {
        case .userMessage: "userMessage"
        case .agentMessage: "agentMessage"
        case .reasoning: "reasoning"
        case .plan: "plan"
        case .commandExecution: "commandExecution"
        case .fileChange: "fileChange"
        case .mcpToolCall: "mcpToolCall"
        case .dynamicToolCall: "dynamicToolCall"
        case .webSearch: "webSearch"
        case .collabAgentToolCall: "collabAgentToolCall"
        case .subAgentActivity: "subAgentActivity"
        case .contextCompaction: "contextCompaction"
        case .imageView: "imageView"
        case .imageGeneration: "imageGeneration"
        case let .reviewMode(entered, _): entered ? "enteredReviewMode" : "exitedReviewMode"
        case .hookPrompt: "hookPrompt"
        case .sleep: "sleep"
        case .functionCallOutput: "functionCallOutput"
        case let .unknown(type, _): type
        }
    }

    private enum Keys: String, CodingKey {
        case id, type, clientId, content, text, phase, summary, command, cwd, status, commandActions, aggregatedOutput
        case exitCode, durationMs, source, processId, changes, server, tool, arguments, result, error, namespace, query, action
        case prompt, model, receiverThreadIds, agentsStates, path, review, startedAtMs, completedAtMs, delivery, questions
        case contentItems, success, kind, agentThreadId, agentPath, reasoningEffort, revisedPrompt, savedPath, fragments
        case name, output
    }

    private struct ErrorMessage: Decodable { var message: String }

    init(id: String, body: Body, startedAtMs: Double? = nil, completedAtMs: Double? = nil) {
        self.id = id
        self.body = body
        self.startedAtMs = startedAtMs
        self.completedAtMs = completedAtMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        startedAtMs = try c.decodeIfPresent(Double.self, forKey: .startedAtMs)
        completedAtMs = try c.decodeIfPresent(Double.self, forKey: .completedAtMs)
        let type = try c.decode(String.self, forKey: .type)
        func string(_ key: Keys) throws -> String? { try c.decodeIfPresent(String.self, forKey: key) }
        switch type {
        case "userMessage":
            body = try .userMessage(
                clientID: string(.clientId), content: c.decodeIfPresent([WireUserInput].self, forKey: .content) ?? []
            )
        case "agentMessage":
            let questions = try string(.delivery) == "async"
                ? c.decodeIfPresent([WireAsyncQuestion].self, forKey: .questions).flatMap { $0.isEmpty ? nil : $0 } : nil
            body = try .agentMessage(text: string(.text) ?? "", phase: string(.phase), questions: questions)
        case "reasoning":
            body = try .reasoning(
                summary: c.decodeIfPresent([String].self, forKey: .summary) ?? [],
                content: c.decodeIfPresent([String].self, forKey: .content) ?? []
            )
        case "plan":
            body = try .plan(text: string(.text) ?? "")
        case "commandExecution":
            body = try .commandExecution(Command(
                command: string(.command) ?? "", cwd: string(.cwd), status: string(.status) ?? "inProgress",
                commandActions: c.decodeIfPresent([WireCommandAction].self, forKey: .commandActions) ?? [],
                aggregatedOutput: string(.aggregatedOutput), exitCode: c.decodeIfPresent(Int.self, forKey: .exitCode),
                durationMs: c.decodeIfPresent(Int.self, forKey: .durationMs), source: string(.source),
                processId: string(.processId)
            ))
        case "fileChange":
            body = try .fileChange(
                changes: c.decodeIfPresent([WireFileUpdate].self, forKey: .changes) ?? [],
                status: string(.status) ?? "inProgress"
            )
        case "mcpToolCall":
            body = try .mcpToolCall(Mcp(
                server: string(.server) ?? "", tool: string(.tool) ?? "", status: string(.status) ?? "inProgress",
                arguments: c.decodeIfPresent(JSONValue.self, forKey: .arguments) ?? .object([:]),
                result: c.decodeIfPresent(JSONValue.self, forKey: .result),
                errorMessage: c.decodeIfPresent(ErrorMessage.self, forKey: .error)?.message
            ))
        case "dynamicToolCall":
            let items = try c.decodeIfPresent([JSONValue].self, forKey: .contentItems) ?? []
            let texts = items.compactMap { $0["type"]?.stringValue == "inputText" ? $0["text"]?.stringValue : nil }
            body = try .dynamicToolCall(Dynamic(
                tool: string(.tool) ?? "", namespace: string(.namespace),
                arguments: c.decodeIfPresent(JSONValue.self, forKey: .arguments) ?? .object([:]),
                status: string(.status) ?? "inProgress", output: texts.isEmpty ? nil : texts.joined(separator: "\n"),
                success: c.decodeIfPresent(Bool.self, forKey: .success)
            ))
        case "webSearch":
            body = try .webSearch(query: string(.query) ?? "", action: c.decodeIfPresent(JSONValue.self, forKey: .action))
        case "collabAgentToolCall":
            body = try .collabAgentToolCall(Collab(
                tool: string(.tool) ?? "", status: string(.status) ?? "inProgress", prompt: string(.prompt),
                model: string(.model), receiverThreadIDs: c.decodeIfPresent([String].self, forKey: .receiverThreadIds) ?? [],
                agentsStates: c.decodeIfPresent([String: WireCollabAgentState].self, forKey: .agentsStates) ?? [:]
            ))
        case "subAgentActivity" where WireSubagentActivity.Kind(rawValue: (try? string(.kind)) ?? "") != nil:
            let kind = try WireSubagentActivity.Kind(rawValue: string(.kind) ?? "") ?? .started
            body = try .subAgentActivity(WireSubagentActivity(
                kind: kind, threadID: string(.agentThreadId) ?? "", path: string(.agentPath) ?? "", model: string(.model),
                effort: string(.reasoningEffort)
            ))
        case "contextCompaction":
            body = .contextCompaction
        case "imageView":
            body = try .imageView(path: string(.path) ?? "")
        case "imageGeneration":
            body = try .imageGeneration(
                status: string(.status) ?? "", revisedPrompt: string(.revisedPrompt), savedPath: string(.savedPath)
            )
        case "enteredReviewMode", "exitedReviewMode":
            body = try .reviewMode(entered: type == "enteredReviewMode", review: string(.review) ?? "")
        case "hookPrompt":
            let fragments = try c.decodeIfPresent([JSONValue].self, forKey: .fragments) ?? []
            body = .hookPrompt(texts: fragments.compactMap { $0["text"]?.stringValue })
        case "sleep":
            body = try .sleep(durationMs: c.decodeIfPresent(Int.self, forKey: .durationMs))
        case "functionCallOutput":
            // A string, or content items whose `input_text` parts carry the text.
            let output = try c.decodeIfPresent(JSONValue.self, forKey: .output)
            let parts = output?.arrayValue?.compactMap { $0["type"]?.stringValue == "input_text" ? $0["text"]?.stringValue : nil }
            body = try .functionCallOutput(
                name: string(.name) ?? "", namespace: string(.namespace),
                output: output?.stringValue ?? parts?.joined(separator: "\n") ?? ""
            )
        default:
            body = try .unknown(type: type, raw: JSONValue(from: decoder))
        }
    }
}

// MARK: Notifications

struct WireItemEvent: Decodable, Sendable {
    var threadId: String
    var turnId: String?
    var item: WireItem
}

struct WireTerminalInteraction: Decodable, Sendable {
    var threadId: String
    var turnId: String
    var itemId: String
    var processId: String
    var stdin: String
}

struct WireDelta: Decodable, Sendable {
    var threadId: String
    var turnId: String?
    var itemId: String
    var delta: String
}

struct WireTurnEvent: Decodable, Sendable {
    var threadId: String
    var turn: WireTurn
}

struct WireThreadID: Decodable, Sendable {
    var threadId: String
}

struct WireThreadStatusEvent: Decodable, Sendable {
    var threadId: String
    var status: WireThreadStatus
}

struct WireThreadName: Decodable, Sendable {
    var threadId: String
    var threadName: String?
}

struct WirePlanUpdate: Decodable, Sendable, Hashable {
    struct Step: Decodable, Sendable, Hashable {
        var step: String
        /// `pending`, `inProgress`, `completed`.
        var status: String
    }

    var threadId: String
    var turnId: String
    var explanation: String?
    var plan: [Step]
}

struct WireErrorEvent: Decodable, Sendable {
    var threadId: String
    var turnId: String?
    var error: WireTurnError
    var willRetry: Bool?
}

struct WireMessage: Decodable, Sendable {
    var threadId: String?
    var message: String
}

struct WireTokenUsage: Decodable, Sendable, Hashable {
    struct Breakdown: Decodable, Sendable, Hashable {
        var totalTokens: Int
        var inputTokens: Int
        var cachedInputTokens: Int
        var cacheWriteInputTokens: Int?
        var outputTokens: Int
        var reasoningOutputTokens: Int
    }

    var total: Breakdown
    var last: Breakdown
    var modelContextWindow: Int?
}

struct WireTokenUsageEvent: Decodable, Sendable {
    var threadId: String
    var turnId: String?
    var tokenUsage: WireTokenUsage
}

struct WireRateLimits: Decodable, Sendable, Hashable {
    struct Window: Decodable, Sendable, Hashable {
        var usedPercent: Double
        var windowDurationMins: Int?
        /// Unix seconds.
        var resetsAt: Double?
    }

    var primary: Window?
    var secondary: Window?
    var planType: String?
}

struct WireRateLimitsEvent: Decodable, Sendable {
    var rateLimits: WireRateLimits
}

struct WireServerRequestResolved: Decodable, Sendable {
    var threadId: String
    var requestId: JSONValue
}

// MARK: Settings

struct WireCollaborationMode: Codable, Sendable, Hashable {
    struct Settings: Codable, Sendable, Hashable {
        var model: String
        var reasoning_effort: String?
        /// Null on update selects the built-in instructions of the mode.
        var developer_instructions: String?

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(model, forKey: .model)
            try c.encode(reasoning_effort, forKey: .reasoning_effort)
            try c.encode(developer_instructions, forKey: .developer_instructions)
        }
    }

    /// `default` or `plan`.
    var mode: String
    var settings: Settings?
}

/// Settings of a thread. `thread/settings/updated` and `thread/resume` always carry the approval policy; settings
/// seeded from `thread/read` before the first turn carry model, effort and directory only.
struct WireThreadSettings: Decodable, Sendable, Hashable {
    var serviceTier: String?
    var cwd: String?
    var approvalPolicy: JSONValue?
    var approvalsReviewer: String?
    var sandboxPolicy: JSONValue?
    var model: String?
    var effort: String?
    var collaborationMode: WireCollaborationMode?
}

struct WireThreadSettingsEvent: Decodable, Sendable {
    var threadId: String
    var threadSettings: WireThreadSettings
}

struct WireModel: Decodable, Sendable, Hashable {
    struct ServiceTier: Decodable, Sendable, Hashable {
        var id: String
    }

    struct Effort: Decodable, Sendable, Hashable {
        var reasoningEffort: String
        var description: String?
    }

    var id: String
    var model: String
    var displayName: String?
    var description: String?
    var hidden: Bool?
    var serviceTiers: [ServiceTier]?
    var supportsFastMode: Bool { serviceTiers?.contains { $0.id == "priority" } == true }
    var supportedReasoningEfforts: [Effort]?
    var defaultReasoningEffort: String?
    var inputModalities: [String]?
    var isDefault: Bool?
}

// MARK: Results

struct WirePage<Element: Decodable & Sendable>: Decodable, Sendable {
    var data: [Element]
    var nextCursor: String?
}

/// One running unified-exec process of a thread (`thread/backgroundTerminals/list`).
struct WireBackgroundTerminal: Decodable, Sendable, Hashable {
    /// Id of the `commandExecution` item that started the process.
    var itemId: String
    var processId: String
    var command: String
    var cwd: String?
}

/// One entry of the server queue of a thread (`thread/queue/list`, `thread/queue/add`).
struct WireQueuedSubmission: Decodable, Sendable, Hashable {
    var id: String
    var clientUserMessageId: String?
    var input: [WireUserInput]
    /// `input` as sent, to send the entry again (`turn/steer`, `turn/start`).
    var rawInput: [JSONValue]

    private enum Keys: String, CodingKey { case id, clientUserMessageId, input }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        id = try container.decode(String.self, forKey: .id)
        clientUserMessageId = try container.decodeIfPresent(String.self, forKey: .clientUserMessageId)
        input = try container.decode([WireUserInput].self, forKey: .input)
        rawInput = try container.decode([JSONValue].self, forKey: .input)
    }
}

struct WireThreadItemEntry: Decodable, Sendable {
    var turnId: String
    var item: WireItem
}

struct WireResumeResult: Decodable, Sendable {
    var serviceTier: String?
    var thread: WireThread
    var model: String?
    var modelProvider: String?
    var cwd: String?
    var approvalPolicy: JSONValue?
    var approvalsReviewer: String?
    var sandbox: JSONValue?
    var reasoningEffort: String?
    var collaborationMode: WireCollaborationMode?

    var settings: WireThreadSettings {
        WireThreadSettings(
            serviceTier: serviceTier, cwd: cwd, approvalPolicy: approvalPolicy, approvalsReviewer: approvalsReviewer, sandboxPolicy: sandbox,
            model: model, effort: reasoningEffort, collaborationMode: collaborationMode
        )
    }
}

struct WireTurnStartResult: Decodable, Sendable {
    var turn: WireTurn
}

extension JSONValue {
    /// Decodes a wire value from JSON-RPC params or result.
    func wire<T: Decodable>(_ type: T.Type) throws -> T { try decode(type) }
}
