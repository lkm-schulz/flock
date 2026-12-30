import AgentKit
import CodexKit
import Foundation
import ShellKit

public enum Provider: String, Codable, Sendable, CaseIterable {
    case claude, codex, antigravity, terminal

    package static let agents = allCases.filter { $0 != .terminal }

    package static func agent(command: String) -> Provider? {
        agents.first { $0.kind.rawValue == command }
    }

    public var kind: AgentKind { self == .antigravity ? .antigravity : AgentKind(rawValue: rawValue) }

    public var capabilities: AgentCapabilities {
        switch self {
        case .codex: CodexThreadCore.liveCapabilities.union([.shellCommand, .cycleMode, .workspaceDiff, .recallQueued])
        case .claude: [
            .interrupt, .liveText, .slashCommands, .queuedPrompts, .recallQueued, .cycleMode, .imagesInPrompt,
            .subagents, .subagentMessages, .interruptSubagent, .backgroundShells, .stopBackgroundShells,
            .compaction, .sendNow, .rewind, .fileRewind, .workspaceDiff,
        ]
        case .antigravity: [
            .interrupt, .liveText, .slashCommands, .cycleMode, .imagesInPrompt, .steer, .queuedPrompts, .recallQueued, .sendNow,
        ]
        case .terminal: []
        }
    }

    /// Antigravity takes no setting from its files that Flock offers, so a reload would change nothing.
    public var canReload: Bool { self == .claude || self == .codex }

    public func handlesLocally(_ command: SlashCommand) -> Bool {
        switch self {
        case .codex: CodexRuntime.isControl(command.text)
        case .claude: ["mode", "model", "effort"].contains(command.name) && !command.arguments.isEmpty
        case .antigravity: ["model", "effort", "mode"].contains(command.name)
        case .terminal: false
        }
    }

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .terminal: "Terminal"
        }
    }
}

public enum AgentAction: Codable, Sendable {
    case setting(AgentSettingID, String)
    case respond(String, RequestResponse)
    case fileRewindPreview(String, lastSeenPromptID: String)
    case rewindWithFiles(String, lastSeenPromptID: String, preview: FileRewindPreview)
    case rewind(String, lastSeenPromptID: String? = nil)
    case compact
    case recallQueued(clientID: String)
    case discard([String])
    case sendNow(PromptSubmission?)
    case shellCommand(String, directory: String)
    case messageSubagent(String, PromptSubmission)
    case stopSubagent(String)
    /// Commands `stopSubagent` returned for the subagent.
    case stopSubagentShells(String, [BackgroundShell])
    case stopShell(String)
    case stopShells
    case commands
    case mcpStatus
    case cycleMode
    case subagent(Subagent)
}

package struct ServiceUpdateStatus: Codable, Sendable {
    package let build: String
    package let blockers: [String]
    package let reservation: UUID?
}

public enum FlockCommand: Codable, Sendable {
    case updateStatus
    case reserveUpdate(force: Bool)
    case cancelUpdate(UUID)
    case catalog
    case discover
    case seen(String)
    case unseen(String)
    case reorder(id: String, index: Int)
    case launch(terminal: String, provider: Provider, directory: String?)
    case editSession(id: String, name: String?, notes: String)
    case setClosed(workspace: String, closed: Bool)
    case workspace(name: String, directory: String)
    case openWorkspace(directory: String)
    case create(workspace: String, name: String, provider: Provider, directory: String, resume: String?,
                additionalDirectories: [String] = [], newWorktree: Bool = false, agentRole: String? = nil)
    case rename(id: String, name: String)
    case generateTitle(id: String)
    case move(session: String, workspace: String)
    case fork(session: String, beforePrompt: String?)
    case fresh(String)
    /// Restarts the agent process and resumes the conversation, so that changed agent settings apply.
    case reload(String)
    case reconnectWithDefaultRole(session: String, role: String)
    case removeMissingFolder(session: String, path: String)
    case trustClaudeFolder(session: String, folder: ClaudeFolder)
    case handoff(String)
    case refreshStatus(String)
    case archive(String)
    case archiveSessions([String])
    case resume(String)
    case continueInterrupted(String)
    case dismissInterrupted([String])
    /// Ends the pause after sleep. The lists together name every paused session.
    case endPause(resume: [String], stop: [String])
    /// Status of the interrupted and the paused sessions.
    case cutOffStatuses
    case importLegacy(session: Catalog.Session, workspace: String)
    case searchMessages(String, workspace: String?, limit: Int)
    case archivedMessages(String)
    /// Facts of one session, or of every session for nil.
    case sessionFacts(String?)
    /// Last prompt and reply of an open or archived session; no value when none is recorded.
    case lastExchange(String)
    case activity(session: String, scope: ActivityScope, generate: Bool, page: Int = 0)
    case replyPreview(String)
    case chat(session: String, revision: UUID?, history: UUID? = nil)
    case pending(Provider)
    case restartCodex(pid: Int32)
    /// Accounts of all agents. `watching` names the agents whose account is on screen.
    case accounts(watching: [Provider])
    case account(Provider, AccountAction)
    /// Whether the prompt field took the message of `AccountOverview.returned`.
    case promptReturned(session: String, clientID: String, placed: Bool)
    case action(session: String, action: AgentAction)
    case submit(session: String, prompt: PromptSubmission)
    case send(session: String, text: String)
    case interrupt(String)
    case interruptAndWithdraw(session: String, clientID: String)
    case answer(session: String, id: String, choice: String)
}

public struct FlockUpdate: Codable, Sendable {
    public var fileRewindPreview: FileRewindPreview?
    package var serviceUpdate: ServiceUpdateStatus?
    public var withdrawn: Bool?
    public var catalog: Catalog?
    public var selected: String?
    package var activity: SessionActivityReport?
    public var replyPreview: String?
    public var chat: Chat?
    public var pending: [AgentRequest]?
    /// Status by session ID (`cutOffStatuses`).
    package var statuses: [String: SessionStatus]?
    public var orphanedCodexPID: Int32?
    public var codexVersionNotice: String?
    public var outcome: RequestOutcome?
    public var accounts: AccountOverview?
    /// Nothing was sent or started. `FlockClient` throws the value.
    var signInRequired: SignInRequired?
    public var commands: [SlashCommandInfo]?
    package var sessionMCP: [SessionMCPServer]?
    public var mode: String?
    package var hits: [MessageHit]?
    package var facts: SessionFactsReport?
    package var lastExchange: SessionPreview?
    public var items: [ConversationItem]?
    public var progress: SubagentProgress?
    /// Commands a stopped subagent left running (`stopSubagent`).
    public var shells: [BackgroundShell]?
    public struct Chat: Codable, Sendable {
        public var revision = UUID()
        public var details: SessionStatus?
        public var conversation: Conversation?
        public var historyID: UUID?
        public var changes: [ConversationUpdate]?
        public var cards: [AgentRequest]?
        public var messages: [Message] = []
        public var requests: [Request] = []
        public var status = "connecting"
        public var error: String?
    }

    public struct Message: Codable, Sendable, Identifiable {
        public let id: UUID
        public let role: String
        public var text: String
    }

    public struct Request: Codable, Sendable, Identifiable {
        public let id: String
        public let prompt: String
        public let choices: [String]
        public let allowsText: Bool
        public var created = Date()
    }
}

extension FlockUpdate.Chat {
    private var hasBlockingRequests: Bool {
        !requests.isEmpty || cards?.contains(where: \.blocksTurn) == true
    }

    public func pending(session: AgentSessionID) -> [AgentRequest] {
        guard status != "disconnected" else { return [] }
        if let cards {
            return cards.map {
                var card = $0
                card.session = session
                return card
            }
        }
        guard status == "blocked" else { return [] }
        return requests.map { request in
            let question = Question(
                id: request.id, question: request.prompt,
                options: request.choices.map { .init(label: $0) }, allowsOther: request.allowsText
            )
            var card = AgentRequest(id: request.id, session: session, created: request.created, kind: .questions([question]))
            card.requiresExplicitAnswer = true
            return card
        }
    }

    mutating func receive(_ event: AgentEvent, historySeen: Bool = false) {
        revision = UUID()
        switch event {
        case .identity, .worktreeDirectory, .outputStarted, .settingsLoaded: break
        case .details(let value): details = value
        case .conversation(let update):
            historyID = UUID()
            if conversation == nil { conversation = Conversation() }
            conversation?.apply(update)
        case .cards(let list):
            cards = list
            if hasBlockingRequests { status = "blocked" }
            else if status == "blocked" { status = "working" }
        case .status(let activity):
            status = hasBlockingRequests ? "blocked" : activity.rawValue
            error = nil
        case .idleWithHistory:
            status = hasBlockingRequests ? "blocked" : (historySeen ? "idle" : "done")
            error = nil
        case .message(let role, let text):
            messages.append(.init(id: UUID(), role: role, text: text))
        case .delta(let text):
            if messages.last?.role == "assistant" {
                messages[messages.count - 1].text += text
            } else {
                messages.append(.init(id: UUID(), role: "assistant", text: text))
            }
        case .history(let history):
            messages = history.map { .init(id: UUID(), role: $0.role, text: $0.text) }
        case let .request(id, prompt, choices, allowsText):
            requests.removeAll { $0.id == id }
            requests.append(.init(id: id, prompt: prompt, choices: choices, allowsText: allowsText || choices.isEmpty))
            status = "blocked"
        case .resolved(let id):
            requests.removeAll { $0.id == id }
            if !hasBlockingRequests, status == "blocked" { status = "working" }
        case .failure(let reason):
            status = "disconnected"
            error = reason
        case .signedOut:
            status = "disconnected"
            error = nil
        }
    }
}

extension PromptSubmission {
    var queueEntry: QueuedPrompt {
        QueuedPrompt(id: clientID, text: text, clientID: clientID, files: files)
    }
}
