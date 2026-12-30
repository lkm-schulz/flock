import Foundation
import HerdrKit

/// One agent conversation running in a Herdr pane: every source and control the chat needs, whatever the agent.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - Identity: `id` and `pane` are fixed. A new conversation in the pane (`/clear`, `/resume`, `/new`) is a new
///   session from `AgentIntegration.session(_:pane:)`.
/// - Streams: every stream method returns a new, independent stream per call, running until the consumer cancels its
///   task or stops iterating.
///   - `conversation()` yields a `.reset` first (with `isComplete: false` while older history still loads), then
///     changes. Item ids are stable across resets. Fails only when the conversation cannot be read; the message names
///     the reason.
///   - `status()` yields the latest status first when one is known, then every change. Never fails.
///   - `requests()` yields the full list of pending requests of this session on every change, oldest first; an
///     answered or withdrawn request leaves the list. Never fails.
/// - Controls return once the agent accepted the input, not once it applied it; the effect shows in the streams.
///   Calls awaited one after another reach the agent in call order.
/// - Capability-gated members: calling one without its capability in `capabilities` throws `AgentError.unsupported`
///   (the default implementations do). The UI hides the control instead of calling it.
/// - Errors: `AgentError`, or the transport error with its message (`HerdrError`).
public protocol AgentSession: Sendable {
    var id: AgentSessionID { get }
    var pane: PaneID { get }
    /// Current controls. A change comes with a `.reset` on `conversation()`, so a reader that rereads on each update
    /// stays current.
    var capabilities: AgentCapabilities { get }
    /// Why the chat can only follow this session, shown in place of the prompt; nil when the chat may send prompts and
    /// answer requests. Changes like `capabilities`.
    var readOnlyReason: String? { get }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error>
    func status() -> AsyncStream<SessionStatus>
    func requests() -> AsyncStream<[AgentRequest]>

    /// Answers a pending request. Throws `AgentError.requestGone` when the request was answered elsewhere or withdrawn,
    /// `AgentError.invalidResponse` when the response does not fit the request kind.
    /// Returns `.needsTerminal` when the agent ignored an approval and keeps its terminal dialog open; the chat then
    /// shows the terminal with `AgentTerminalDialog.pendingRequest`.
    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome

    /// Starts a turn while idle. During a turn, delivery selects steering without flushing the queue or queuing until the turn ends.
    func send(_ prompt: PromptSubmission) async throws
    /// Stops the running turn. Capability `interrupt`.
    func interrupt() async throws
    /// Interrupts the turn and returns true only after rewinding the unanswered prompt with this client ID.
    func interruptAndWithdraw(clientID: String) async throws -> Bool
    /// Sets a setting from `SessionStatus.settings` to the id of one of its options (or free text for a setting
    /// without options). Throws `AgentError.unsupported` for a setting that is not editable.
    func setSetting(_ setting: AgentSettingID, to value: String) async throws

    // MARK: Slash Commands (capability `slashCommands`)

    /// Commands the session accepts; `projectDirectory` adds the commands of that project. Never throws: unreadable
    /// sources are skipped. Each name appears once.
    func commands(projectDirectory: URL?) async -> [SlashCommandInfo]
    func run(_ command: SlashCommand) async throws
    func handlesLocally(_ command: SlashCommand) -> Bool

    // MARK: Queue (capability `queuedPrompts`)

    /// Empties the queue of prompts sent while a turn runs; `prompts` are the queued texts in send order. An agent that
    /// lists its queue (`Conversation.queuedPrompts`) drops every listed entry.
    func discardQueuedPrompts(_ prompts: [String]) async throws

    func recallQueued(clientID: String) async throws

    // MARK: Send Now (capability `sendNow`)

    /// Sends every queued prompt, oldest first, then `prompt`, without waiting for the running turn to end: each joins
    /// the running turn, or the first starts a turn while none runs and the rest join it. Queued prompts leave the queue
    /// and keep their client ids. `prompt` nil sends the queue only.
    func sendNow(_ prompt: PromptSubmission?) async throws
    /// Dispatch an explicitly confirmed user command through the provider in the reviewed directory.
    func runShellCommand(_ command: String, directory: String) async throws

    // MARK: Rewind (capability `rewind`)

    /// Drops the conversation from the user prompt item `promptID` on; the agent continues before that prompt.
    func rewind(beforePrompt promptID: String) async throws
    /// The latest prompt visible when the user confirmed the rewind, for agents that check the history boundary.
    func rewind(beforePrompt promptID: String, lastSeenPromptID: String) async throws
    func fileRewindPreview(beforePrompt promptID: String, lastSeenPromptID: String) async throws -> FileRewindPreview
    func rewindWithFiles(beforePrompt promptID: String, lastSeenPromptID: String, preview: FileRewindPreview) async throws

    // MARK: Compaction (capability `compaction`)

    func compact() async throws

    // MARK: Background Shells (capability `stopBackgroundShells`)

    /// Stops the running background shell `id` (`BackgroundShell.id`); a shell that already ended is no error. The end
    /// shows in the shell list of `conversation()`.
    func stopBackgroundShell(_ id: BackgroundShell.ID) async throws
    /// Stops the running background shells of the session. Claude Code stops the tracked calls individually.
    /// Codex `/stop` also stops shells the conversation does not list yet.
    func stopBackgroundShells() async throws

    // MARK: Subagents (capability `subagents`, `subagentMessages`, `interruptSubagent`)

    /// Items of one subagent conversation, with the `conversation()` element contract. Waits silently while the agent
    /// has not reported the subagent conversation yet.
    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error>
    /// Progress of one subagent: whole conversation first, then every change.
    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error>
    /// Sends a message to a running subagent.
    func message(_ prompt: PromptSubmission, toSubagent subagent: Subagent) async throws
    /// Stops the running turn of a subagent; the main conversation reports the subagent stopped. Returns the commands the
    /// subagent left running, for `stopShells(_:of:)`. A subagent that runs no turn shows how it ended; throws when the
    /// agent reports no end.
    func interrupt(subagent: Subagent) async throws -> [BackgroundShell]
    /// Stops `shells`, which `interrupt(subagent:)` returned for `subagent`, and no other command.
    func stopShells(_ shells: [BackgroundShell], of subagent: Subagent) async throws

    // MARK: Mode Cycling (capability `cycleMode`)

    /// Sends `keys` (the agent shortcut for the next mode) once and returns the option id of the mode the agent shows
    /// afterwards; nil when it shows none.
    func cycleMode(pressing keys: [PaneKey]) async throws -> String?

    // MARK: Terminal (capabilities `terminalDialogs`, `terminalInput`)

    /// The command opens a terminal dialog the chat cannot show, so the chat shows the terminal while it is open.
    func opensTerminalDialog(_ command: SlashCommand) -> Bool
    /// Opens `dialog` in the pane (sends the keys or command that open it; nothing for `pendingRequest`).
    func openTerminalDialog(_ dialog: AgentTerminalDialog) async throws
    /// `dialog` shows on `screen`, a plain-text read of the pane. Pure.
    func terminalDialogShows(_ dialog: AgentTerminalDialog, screen: String) -> Bool
    /// `dialog` shows in the pane now, read by the session itself, for agents whose dialogs a plain-text read cannot
    /// tell (Claude Code tells its prompt input from a dimmed suggestion only by ANSI style). Errors: the pane read.
    func terminalDialogIsOpen(_ dialog: AgentTerminalDialog) async throws -> Bool
    /// Text typed into the terminal prompt of the agent, for the chat draft to take over; nil when the prompt is empty
    /// or not visible. `items` are the conversation items, to restore a rewound prompt with its pasted parts.
    func terminalDraft(items: [ConversationItem]) async throws -> TerminalDraft?
    /// Empties the terminal prompt after its text moved to the chat draft.
    func clearTerminalDraft(_ draft: TerminalDraft) async throws

    /// Prompt `text` reduced for comparing a sent prompt with its recorded user prompt: markup the agent adds to a
    /// recorded prompt removed, whitespace runs collapsed to one space. Applied to both texts. Pure.
    func normalizedPromptText(_ text: String) -> String
}

public extension AgentSession {
    var readOnlyReason: String? { nil }
    func interruptAndWithdraw(clientID: String) async throws -> Bool {
        try await interrupt()
        return false
    }
    func commands(projectDirectory: URL?) async -> [SlashCommandInfo] { [] }
    func handlesLocally(_ command: SlashCommand) -> Bool { false }
    func run(_ command: SlashCommand) async throws { throw AgentError.unsupported("Slash commands") }
    func discardQueuedPrompts(_ prompts: [String]) async throws { throw AgentError.unsupported("Prompt queue") }

    func recallQueued(clientID: String) async throws { throw AgentError.unsupported("Message recall") }
    func runShellCommand(_ command: String, directory: String) async throws {
        throw AgentError.unsupported("Shell commands")
    }
    func sendNow(_ prompt: PromptSubmission?) async throws { throw AgentError.unsupported("Send now") }
    func rewind(beforePrompt promptID: String) async throws { throw AgentError.unsupported("Rewind") }
    func fileRewindPreview(beforePrompt promptID: String, lastSeenPromptID: String) async throws -> FileRewindPreview {
        throw AgentError.unsupported("File rewind")
    }
    func rewindWithFiles(beforePrompt promptID: String, lastSeenPromptID: String, preview: FileRewindPreview) async throws {
        throw AgentError.unsupported("File rewind")
    }
    func rewind(beforePrompt promptID: String, lastSeenPromptID: String) async throws {
        try await rewind(beforePrompt: promptID)
    }
    func compact() async throws { throw AgentError.unsupported("Compaction") }
    func stopBackgroundShell(_ id: BackgroundShell.ID) async throws { throw AgentError.unsupported("Stopping shells") }
    func stopBackgroundShells() async throws { throw AgentError.unsupported("Stopping shells") }

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        AsyncThrowingStream { $0.finish(throwing: AgentError.unsupported("Subagent conversations")) }
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        AsyncThrowingStream { $0.finish(throwing: AgentError.unsupported("Subagent progress")) }
    }

    func message(_ prompt: PromptSubmission, toSubagent subagent: Subagent) async throws {
        throw AgentError.unsupported("Subagent messages")
    }

    func interrupt(subagent: Subagent) async throws -> [BackgroundShell] { throw AgentError.unsupported("Stopping subagents") }
    func stopShells(_ shells: [BackgroundShell], of subagent: Subagent) async throws {
        throw AgentError.unsupported("Stopping subagents")
    }

    func cycleMode(pressing keys: [PaneKey]) async throws -> String? { throw AgentError.unsupported("Mode cycling") }
    func opensTerminalDialog(_ command: SlashCommand) -> Bool { false }
    func openTerminalDialog(_ dialog: AgentTerminalDialog) async throws { throw AgentError.unsupported("Terminal dialogs") }
    func terminalDialogShows(_ dialog: AgentTerminalDialog, screen: String) -> Bool { false }
    func terminalDialogIsOpen(_ dialog: AgentTerminalDialog) async throws -> Bool {
        throw AgentError.unsupported("Terminal dialogs")
    }
    func terminalDraft(items: [ConversationItem]) async throws -> TerminalDraft? { nil }
    func clearTerminalDraft(_ draft: TerminalDraft) async throws { throw AgentError.unsupported("Terminal input") }

    /// Whitespace runs collapsed to one space.
    func normalizedPromptText(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// A prompt the chat sends.
public struct PromptSubmission: Sendable, Hashable, Codable {
    public enum Delivery: String, Sendable, Codable {
        case steer
        case queue
    }

    /// Omitted by older clients and callers that use the provider default.
    public var delivery: Delivery?
    public var text: String
    /// Runtimes send supported media directly and include other file paths in the text.
    public var files: [URL]
    /// Id the chat gives the prompt to match it to its conversation item (`UserPrompt.clientID`).
    public var clientID: String

    public init(text: String, files: [URL] = [], clientID: String = UUID().uuidString, delivery: Delivery? = nil) {
        self.delivery = delivery
        self.text = text
        self.files = files
        self.clientID = clientID
    }
}

/// Outcome of `AgentSession.respond`.
public enum RequestOutcome: Sendable, Hashable, Codable {
    case accepted
    /// The agent ignored the answer; its terminal dialog stays open and takes the answer there.
    case needsTerminal
}

/// A terminal dialog of the agent that the chat shows by switching the split to the terminal.
public enum AgentTerminalDialog: Sendable, Hashable {
    /// The rewind picker.
    case rewind
    /// A slash command that opens a dialog (`AgentSession.opensTerminalDialog`).
    case command(SlashCommand)
    /// The dialog of a request the agent takes only in the terminal (`RequestOutcome.needsTerminal`); already open.
    case pendingRequest
}

/// Text from the terminal prompt of the agent, for the chat draft.
public struct TerminalDraft: Sendable, Hashable {
    /// The matched prompt with its pasted parts and line breaks when the input restores a recorded prompt; otherwise
    /// the text as shown.
    public var text: String
    /// Item id of the matched prompt, for an agent whose `clearTerminalDraft` hides that prompt (Claude Code); nil
    /// otherwise.
    public var promptID: String?
    /// Opaque to the UI: what `clearTerminalDraft` needs to empty the input (Claude Code: the rows shown).
    public var rows: [String]

    public init(text: String, promptID: String? = nil, rows: [String] = []) {
        self.text = text
        self.promptID = promptID
        self.rows = rows
    }
}

/// Progress of one subagent for the subagent tray.
public struct SubagentProgress: Sendable, Hashable, Codable {
    /// The latest tool: name and one-line input summary; kind and state when the agent maps its tools to kinds.
    public struct Tool: Sendable, Hashable, Codable {
        public var name: String
        public var summary: String
        /// Nil: the name alone describes the tool (Claude Code tool names).
        public var kind: ToolKind?
        public var isRunning: Bool

        public init(name: String, summary: String, kind: ToolKind? = nil, isRunning: Bool = false) {
            self.name = name
            self.summary = summary
            self.kind = kind
            self.isRunning = isRunning
        }

        /// The tool with kind and state; output and input left out, so streamed output changes no progress.
        public init(_ tool: ToolUse) {
            self.init(name: tool.name, summary: tool.summary, kind: tool.kind, isRunning: tool.isRunning)
        }
    }

    /// Distinct tools so far.
    public var toolCount: Int
    public var lastTool: Tool?
    /// Tokens in the subagent context after its latest request; nil before the first.
    public var contextTokens: Int?

    public init(toolCount: Int = 0, lastTool: Tool? = nil, contextTokens: Int? = nil) {
        self.toolCount = toolCount
        self.lastTool = lastTool
        self.contextTokens = contextTokens
    }
}

/// Failure of an agent session operation. Every case carries the text shown to the user.
public enum AgentError: Error, Sendable, Hashable, LocalizedError {
    /// The session lacks the capability; the value names the feature.
    case unsupported(String)
    /// The request was answered elsewhere, withdrawn, or its turn ended.
    case requestGone(id: String)
    /// The response does not fit the request kind.
    case invalidResponse(String)
    /// The agent rejected the input; the value is its message.
    case rejected(String)
    /// The session is not reachable (agent exited, connection lost); the value is the reason.
    case unavailable(String)
    /// The agent received the input, but a step after the delivery failed; the value is the reason. The caller treats
    /// the input as sent (keeps a sent message) and shows the reason.
    case deliveredWithProblem(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupported(feature): "\(feature) isn't available for this agent."
        case .requestGone: "The request was already answered or withdrawn."
        case let .invalidResponse(reason): "Invalid response: \(reason)"
        case let .rejected(message): message
        case let .unavailable(reason): "The agent isn't reachable: \(reason)"
        case let .deliveredWithProblem(reason): reason
        }
    }
}
