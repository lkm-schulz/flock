import AgentKit
import Foundation
import HerdrKit
import Synchronization

/// `AgentSession` held in memory. `send(_:)` changes the conversation, `setStatus` and `add(_:)` the status and the
/// pending requests, `setSubagent` the content of a subagent; controls are recorded in `calls`. Every capability is
/// granted unless `capabilities` says otherwise; members without their capability throw `AgentError.unsupported`, like the protocol defaults.
public final class FakeAgentSession: AgentSession {
    /// A control call, in call order.
    public enum Call: Sendable, Hashable {
        case send(PromptSubmission)
        case interrupt
        case setSetting(AgentSettingID, String)
        case run(SlashCommand)
        case discardQueuedPrompts([String])
        case rewind(String)
        case compact
        case message(PromptSubmission, subagentID: String)
        case interruptSubagent(String)
        case cycleMode([PaneKey])
        case openTerminalDialog(AgentTerminalDialog)
        case clearTerminalDraft(TerminalDraft)
    }

    private struct State {
        var conversation = Conversation()
        var status: SessionStatus?
        var requests: [AgentRequest] = []
        var responses: [String: RequestResponse] = [:]
        var calls: [Call] = []
        var subagents: [String: [ConversationItem]] = [:]
        var progress: [String: SubagentProgress] = [:]
        var slashCommands: [SlashCommandInfo] = []
        var draft: TerminalDraft?
        var holdsConversation = false
    }

    public let id: AgentSessionID
    public let pane: PaneID
    public let capabilities: AgentCapabilities
    /// Returned by `respond` for approvals.
    public let approvalOutcome: RequestOutcome
    /// Commands for which `opensTerminalDialog` is true.
    public let dialogCommands: Set<String>
    private let state: Mutex<State>
    private let conversationUpdates = Broadcast<ConversationUpdate>()
    private let statusUpdates = Broadcast<SessionStatus>()
    private let requestUpdates = Broadcast<[AgentRequest]>()
    /// Ids of subagents whose content changed.
    private let subagentUpdates = Broadcast<String>()

    public init(
        id: AgentSessionID = AgentSessionID(kind: "fake", value: "session"), pane: PaneID = PaneID(rawValue: "w1:p1"),
        capabilities: AgentCapabilities = AgentCapabilities(rawValue: ~0), items: [ConversationItem] = [],
        status: SessionStatus? = nil, requests: [AgentRequest] = [], slashCommands: [SlashCommandInfo] = [],
        dialogCommands: Set<String> = [], approvalOutcome: RequestOutcome = .accepted
    ) {
        self.id = id
        self.pane = pane
        self.capabilities = capabilities
        self.dialogCommands = dialogCommands
        self.approvalOutcome = approvalOutcome
        var initial = State()
        initial.conversation = Conversation(items: items)
        initial.status = status
        initial.slashCommands = slashCommands
        initial.requests = requests.sorted { $0.created < $1.created }
        state = Mutex(initial)
    }

    // MARK: Test Controls

    public var calls: [Call] { state.withLock { $0.calls } }
    public var responses: [String: RequestResponse] { state.withLock { $0.responses } }
    public var current: Conversation { state.withLock { $0.conversation } }

    public func send(_ update: ConversationUpdate) {
        state.withLock { $0.conversation.apply(update) }
        conversationUpdates.send(update)
    }

    public func setStatus(_ status: SessionStatus) {
        state.withLock { $0.status = status }
        statusUpdates.send(status)
    }

    public func add(_ request: AgentRequest) {
        requestUpdates.send(state.withLock { state in
            state.requests.append(request)
            state.requests.sort { $0.created < $1.created }
            return state.requests
        })
    }

    public func setRequests(_ requests: [AgentRequest]) {
        state.withLock { $0.requests = requests }
        requestUpdates.send(requests)
    }

    /// Commands `commands(projectDirectory:)` returns from now on.
    public func setSlashCommands(_ commands: [SlashCommandInfo]) { state.withLock { $0.slashCommands = commands } }

    /// Sets the content of a subagent; nil `items` keeps its conversation waiting.
    public func setSubagent(_ subagentID: String, items: [ConversationItem]?, progress: SubagentProgress? = nil) {
        state.withLock { state in
            state.subagents[subagentID] = items
            state.progress[subagentID] = progress
        }
        subagentUpdates.send(subagentID)
    }

    public func setTerminalDraft(_ draft: TerminalDraft?) { state.withLock { $0.draft = draft } }

    /// Later conversation streams deliver no snapshot until `send` delivers a `.reset`.
    public func holdConversation() { state.withLock { $0.holdsConversation = true } }

    /// Fails every open conversation stream with `error`.
    public func failConversation(_ error: any Error) { conversationUpdates.finish(throwing: error) }

    // MARK: AgentSession

    public func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        // Registered before the snapshot is read: an update sent in between is applied twice, which upserts tolerate.
        let live = conversationUpdates.stream()
        let (snapshot, holds) = state.withLock { ($0.conversation, $0.holdsConversation) }
        return AsyncThrowingStream { continuation in
            if !holds {
                for update in Self.updates(recreating: snapshot) { continuation.yield(update) }
            }
            let task = Task {
                do {
                    for try await update in live { continuation.yield(update) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func status() -> AsyncStream<SessionStatus> {
        let live = statusUpdates.nonThrowingStream()
        let current = state.withLock { $0.status }
        return Self.prefixed(current, live)
    }

    public func requests() -> AsyncStream<[AgentRequest]> {
        let live = requestUpdates.nonThrowingStream()
        let current = state.withLock { $0.requests }
        return Self.prefixed(current, live)
    }

    public func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        let (found, remaining) = try state.withLock { state throws(AgentError) in
            guard let found = state.requests.first(where: { $0.id == request }) else { throw .requestGone(id: request) }
            if case .release = response, !capabilities.contains(.releaseRequest) { throw .unsupported("Release") }
            state.responses[request] = response
            state.requests.removeAll { $0.id == request }
            return (found, state.requests)
        }
        requestUpdates.send(remaining)
        if case .approval = found.kind, case .choose = response { return approvalOutcome }
        return .accepted
    }

    public func send(_ prompt: PromptSubmission) async throws { record(.send(prompt)) }

    public func interrupt() async throws {
        try require(.interrupt, "Interrupt")
        record(.interrupt)
    }

    public func setSetting(_ setting: AgentSettingID, to value: String) async throws {
        record(.setSetting(setting, value))
    }

    public func commands(projectDirectory: URL?) async -> [SlashCommandInfo] {
        capabilities.contains(.slashCommands) ? state.withLock { $0.slashCommands } : []
    }

    public func run(_ command: SlashCommand) async throws {
        try require(.slashCommands, "Slash commands")
        record(.run(command))
    }

    public func discardQueuedPrompts(_ prompts: [String]) async throws {
        try require(.queuedPrompts, "Prompt queue")
        record(.discardQueuedPrompts(prompts))
    }

    public func rewind(beforePrompt promptID: String) async throws {
        try require(.rewind, "Rewind")
        record(.rewind(promptID))
    }

    public func compact() async throws {
        try require(.compaction, "Compaction")
        record(.compact)
    }

    /// A subagent without items waits silently, like one the agent has not reported yet.
    public func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        subagentStream(subagent, "Subagent conversations") { state in
            state.subagents[subagent.id].map { .reset($0, isComplete: true) }
        }
    }

    public func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        subagentStream(subagent, "Subagent progress") { $0.progress[subagent.id] }
    }

    public func message(_ prompt: PromptSubmission, toSubagent subagent: Subagent) async throws {
        try require(.subagentMessages, "Subagent messages")
        record(.message(prompt, subagentID: subagent.id))
    }

    public func interrupt(subagent: Subagent) async throws -> [BackgroundShell] {
        try require(.interruptSubagent, "Stopping subagents")
        record(.interruptSubagent(subagent.id))
        return []
    }

    /// Moves `.mode` to its next option in `SessionStatus.settings`; nil without such a setting.
    public func cycleMode(pressing keys: [PaneKey]) async throws -> String? {
        try require(.cycleMode, "Mode cycling")
        record(.cycleMode(keys))
        guard var status = state.withLock({ $0.status }), let index = status.settings.firstIndex(where: { $0.id == .mode }),
              !status.settings[index].options.isEmpty else { return nil }
        let options = status.settings[index].options
        let position = options.firstIndex { $0.id == status.settings[index].current } ?? -1
        let next = options[(position + 1) % options.count].id
        status.settings[index].current = next
        setStatus(status)
        return next
    }

    public func opensTerminalDialog(_ command: SlashCommand) -> Bool {
        capabilities.contains(.terminalDialogs) && command.arguments.isEmpty && dialogCommands.contains(command.name)
    }

    public func openTerminalDialog(_ dialog: AgentTerminalDialog) async throws {
        try require(.terminalDialogs, "Terminal dialogs")
        record(.openTerminalDialog(dialog))
    }

    /// True when `screen` contains the dialog title (`AgentTerminalDialog` description).
    public func terminalDialogShows(_ dialog: AgentTerminalDialog, screen: String) -> Bool {
        capabilities.contains(.terminalDialogs) && screen.contains(String(describing: dialog))
    }

    public func terminalDraft(items: [ConversationItem]) async throws -> TerminalDraft? {
        capabilities.contains(.terminalInput) ? state.withLock { $0.draft } : nil
    }

    public func clearTerminalDraft(_ draft: TerminalDraft) async throws {
        try require(.terminalInput, "Terminal input")
        state.withLock { $0.draft = nil }
        record(.clearTerminalDraft(draft))
    }

    // MARK: Helpers

    /// `value` of the subagent now and after each `setSubagent`.
    private func subagentStream<Element: Sendable>(
        _ subagent: Subagent, _ feature: String, _ value: @escaping @Sendable (State) -> Element?
    ) -> AsyncThrowingStream<Element, Error> {
        guard capabilities.contains(.subagents) else {
            return AsyncThrowingStream { $0.finish(throwing: AgentError.unsupported(feature)) }
        }
        let live = subagentUpdates.nonThrowingStream(initial: subagent.id)
        return AsyncThrowingStream { continuation in
            let task = Task {
                for await id in live where id == subagent.id {
                    if let element = self.state.withLock({ value($0) }) { continuation.yield(element) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func record(_ call: Call) { state.withLock { $0.calls.append(call) } }

    private func require(_ capability: AgentCapabilities, _ feature: String) throws {
        guard capabilities.contains(capability) else { throw AgentError.unsupported(feature) }
    }

    /// Updates that rebuild `conversation` from an empty one.
    static func updates(recreating conversation: Conversation) -> [ConversationUpdate] {
        var updates: [ConversationUpdate] = [.reset(conversation.items, isComplete: conversation.isComplete)]
        if let title = conversation.title { updates.append(.title(title)) }
        if !conversation.subagents.isEmpty { updates.append(.subagents(conversation.subagents)) }
        if !conversation.backgroundShells.isEmpty { updates.append(.backgroundShells(conversation.backgroundShells)) }
        if let compacting = conversation.compacting { updates.append(.compacting(compacting)) }
        if !conversation.queuedPrompts.isEmpty { updates.append(.queuedPrompts(conversation.queuedPrompts)) }
        return updates
    }

    private static func prefixed<Element: Sendable>(_ first: Element?, _ live: AsyncStream<Element>) -> AsyncStream<Element> {
        AsyncStream { continuation in
            if let first { continuation.yield(first) }
            let task = Task {
                for await value in live { continuation.yield(value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `AgentIntegration` serving the sessions passed to `init` or `add`, keyed by session id; `session(_:pane:)` builds
/// an empty `FakeAgentSession` for unknown ids. `followSessionChanges` returns at once.
public final class FakeAgentIntegration: AgentIntegration {
    public let kind: AgentKind
    public let displayName: String
    private let sessions: Mutex<[AgentSessionID: FakeAgentSession]>
    private let setupState: IntegrationSetup
    public let chatKeySettings: (any ChatKeySettings)?
    public let keymaps: (any AgentKeymapSource)?

    public init(
        kind: AgentKind = "fake", displayName: String = "Fake Agent", sessions: [FakeAgentSession] = [],
        setup: IntegrationSetup = IntegrationSetup(), chatKeySettings: (any ChatKeySettings)? = nil,
        keymap: AgentKeymap? = nil
    ) {
        self.kind = kind
        self.displayName = displayName
        self.sessions = Mutex(Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { $1 }))
        setupState = setup
        self.chatKeySettings = chatKeySettings
        keymaps = keymap.map(FixedAgentKeymapSource.init)
    }

    public func add(_ session: FakeAgentSession) {
        sessions.withLock { $0[session.id] = session }
    }

    public func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession {
        sessions.withLock { sessions in
            if let session = sessions[id] { return session }
            let session = FakeAgentSession(id: id, pane: pane)
            sessions[id] = session
            return session
        }
    }

    public func setup() async -> IntegrationSetup { setupState }
}

/// `AgentKeymapSource` whose keymap never changes.
private struct FixedAgentKeymapSource: AgentKeymapSource {
    let defaults: AgentKeymap

    func keymaps() -> AsyncThrowingStream<AgentKeymap, Error> { AsyncThrowingStream { $0.yield(defaults) } }
}
