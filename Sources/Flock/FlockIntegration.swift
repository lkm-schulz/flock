import AgentKit
import ClaudeKit
import CodexKit
import FlockKit
import Foundation
import HerdrKit
import Synchronization

final class FlockIntegration: AgentIntegration {
    let provider: Provider
    private let recovery = Mutex<Int32?>(nil)

    init(provider: Provider) { self.provider = provider }

    func sessionProblem(of agent: Agent) -> SessionProblem? {
        guard provider == .codex, let pid = recovery.withLock({ $0 }) else { return nil }
        return Self.orphanedDaemon(pid)
    }

    static func orphanedDaemon(_ pid: Int32) -> SessionProblem {
        SessionProblem(
            "The Codex daemon (PID \(pid)) lost its socket. Restarting interrupts running Codex sessions.",
            action: .init(id: "restart-daemon", title: "Restart Codex Daemon") {
                _ = try await FlockClient().perform(.restartCodex(pid: pid))
                return "Reconnect any disconnected Codex sessions."
            }
        )
    }

    var kind: AgentKind { provider.kind }
    var displayName: String { provider.name }

    func pendingRequests() -> AsyncStream<[AgentRequest]> {
        AsyncStream { continuation in
            let task = Task { [self] in
                while !Task.isCancelled {
                    if let update = try? await FlockClient().perform(.pending(provider)) {
                        recovery.withLock { $0 = update.orphanedCodexPID }
                        continuation.yield(update.pending ?? [])
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func session(_ id: AgentSessionID, pane: PaneID) -> any AgentSession {
        FlockSession(id: id, pane: pane, provider: provider)
    }
}

private struct FlockSession: AgentSession {
    let id: AgentSessionID
    let pane: PaneID
    let provider: Provider
    var capabilities: AgentCapabilities { provider.capabilities }
    private let source: ChatSource

    init(id: AgentSessionID, pane: PaneID, provider: Provider) {
        self.provider = provider
        self.id = id
        self.pane = pane
        source = ChatSource(session: id.value)
    }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var previous: Conversation?
                var historyID: UUID?
                for await snapshot in await source.updates() {
                    let rich = snapshot.chat?.conversation
                    if historyID != nil, historyID == snapshot.base, let changes = snapshot.chat?.changes,
                       snapshot.issue == nil, snapshot.chat?.error == nil {
                        for update in changes { continuation.yield(update) }
                        previous = rich
                        historyID = snapshot.chat?.historyID
                        continue
                    }
                    let messages = snapshot.chat?.messages ?? []
                    var items = rich?.items ?? messages.map { message in
                        item(message, working: snapshot.chat?.status == "working" && message.id == messages.last?.id)
                    }
                    if let issue = snapshot.issue ?? snapshot.chat?.error {
                        items.append(ConversationItem(id: "disconnect", content: .notice(.init(kind: .disconnected, text: issue))))
                    }
                    let complete = rich?.isComplete ?? (snapshot.chat?.status != "connecting")
                    for update in ConversationUpdate.snapshotUpdates(from: previous, to: items, isComplete: complete) {
                        continuation.yield(update)
                    }
                    if previous?.title != rich?.title { continuation.yield(.title(rich?.title)) }
                    if previous?.subagents != rich?.subagents { continuation.yield(.subagents(rich?.subagents ?? [])) }
                    if previous?.backgroundShells != rich?.backgroundShells {
                        continuation.yield(.backgroundShells(rich?.backgroundShells ?? []))
                    }
                    if previous?.queuedPrompts != rich?.queuedPrompts { continuation.yield(.queuedPrompts(rich?.queuedPrompts ?? [])) }
                    if previous?.compacting != rich?.compacting { continuation.yield(.compacting(rich?.compacting)) }
                    historyID = snapshot.issue == nil && snapshot.chat?.error == nil ? snapshot.chat?.historyID : nil
                    previous = rich ?? Conversation()
                    previous?.apply(.reset(items, isComplete: complete))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func item(_ message: FlockUpdate.Message, working: Bool) -> ConversationItem {
        let key = message.id.uuidString
        let content: ConversationItem.Content
        switch message.role {
        case "user":
            content = .userPrompt(UserPrompt(parts: [.typed(message.text)]))
        case "assistant":
            return ConversationItem(id: key, content: .assistantText(message.text), isProvisional: working)
        case "tool":
            let parts = message.text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
            content = .tool(ToolUse(
                id: key, name: String(parts.first ?? ""), kind: .other,
                summary: parts.count > 1 ? String(parts[1]) : "",
                status: working ? .running : .completed, output: parts.count > 2 ? String(parts[2]) : nil
            ))
        default:
            content = .notice(Notice(kind: message.text == "Interrupted" ? .interrupted : .info, text: message.text))
        }
        return ConversationItem(id: key, content: content)
    }

    func status() -> AsyncStream<SessionStatus> {
        AsyncStream { continuation in
            let task = Task {
                var previous: SessionStatus?
                var git: GitStatus?
                var worktree: String?
                var refreshed = Date.distantPast
                for await snapshot in await source.updates(ticking: true) {
                    guard var status = snapshot.chat?.details else { continue }
                    if let directory = status.currentDirectory {
                        if previous?.currentDirectory != directory {
                            worktree = await Task.detached { GitStatus.linkedWorktree(in: directory) }.value
                            refreshed = .distantPast
                        }
                        if status.git == nil {
                            if Date().timeIntervalSince(refreshed) >= 10 {
                                git = await GitStatus.read(in: directory)
                                refreshed = Date()
                            }
                            status.git = git
                        }
                        status.worktree = status.worktree ?? worktree
                    }
                    if previous != status { continuation.yield(status) }
                    previous = status
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func requests() -> AsyncStream<[AgentRequest]> {
        AsyncStream { continuation in
            let task = Task {
                var previous: [AgentRequest]?
                for await snapshot in await source.updates() {
                    let requests = snapshot.issue == nil ? snapshot.chat?.pending(session: id) ?? [] : []
                    if previous != requests { continuation.yield(requests) }
                    previous = requests
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func respond(to request: String, with response: RequestResponse) async throws -> RequestOutcome {
        try await perform(.respond(request, response)).outcome ?? .accepted
    }

    func send(_ prompt: PromptSubmission) async throws {
        _ = try await FlockClient().perform(.submit(session: id.value, prompt: prompt))
    }

    func runShellCommand(_ command: String, directory: String) async throws {
        _ = try await perform(.shellCommand(command, directory: directory))
    }

    func sendNow(_ prompt: PromptSubmission?) async throws { _ = try await perform(.sendNow(prompt)) }

    func interrupt(subagent: Subagent) async throws -> [BackgroundShell] {
        try await perform(.stopSubagent(subagent.id)).shells ?? []
    }

    func stopShells(_ shells: [BackgroundShell], of subagent: Subagent) async throws {
        _ = try await perform(.stopSubagentShells(subagent.id, shells))
    }

    func stopBackgroundShell(_ id: BackgroundShell.ID) async throws { _ = try await perform(.stopShell(id)) }

    func stopBackgroundShells() async throws { _ = try await perform(.stopShells) }

    func normalizedPromptText(_ text: String) -> String {
        if provider == .codex { return CodexThreadCore.normalizedPromptText(text) }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func perform(_ action: AgentAction) async throws -> FlockUpdate {
        try await FlockClient().perform(.action(session: id.value, action: action))
    }

    func commands(projectDirectory: URL?) async -> [SlashCommandInfo] {
        var commands = (try? await perform(.commands).commands) ?? []
        commands.removeAll { $0.name == "fork" && $0.source == .builtIn }
        commands.append(.init(name: "fork", description: "Continue this conversation in a new session", source: .builtIn))
        if !commands.contains(where: { $0.name == "clear" }) {
            commands.append(.init(name: "clear", description: "Archive and start a new conversation", source: .builtIn))
        }
        for page in AgentPreferencesPage.allCases {
            for name in page.commands where !commands.contains(where: { $0.name == name }) {
                commands.append(.init(name: name, description: "Open \(page.rawValue)", source: .builtIn))
            }
        }
        return commands
    }

    func run(_ command: SlashCommand) async throws { try await send(PromptSubmission(text: command.text)) }

    func handlesLocally(_ command: SlashCommand) -> Bool { provider.handlesLocally(command) }

    func rewind(beforePrompt promptID: String) async throws { _ = try await perform(.rewind(promptID)) }

    func fileRewindPreview(beforePrompt promptID: String, lastSeenPromptID: String) async throws -> FileRewindPreview {
        guard let preview = try await perform(.fileRewindPreview(promptID, lastSeenPromptID: lastSeenPromptID)).fileRewindPreview else {
            throw AgentError.rejected("Claude Code returned no file preview.")
        }
        return preview
    }

    func rewindWithFiles(beforePrompt promptID: String, lastSeenPromptID: String, preview: FileRewindPreview) async throws {
        _ = try await perform(.rewindWithFiles(promptID, lastSeenPromptID: lastSeenPromptID, preview: preview))
    }

    func rewind(beforePrompt promptID: String, lastSeenPromptID: String) async throws {
        _ = try await perform(.rewind(promptID, lastSeenPromptID: lastSeenPromptID))
    }

    func compact() async throws { _ = try await perform(.compact) }

    func discardQueuedPrompts(_ prompts: [String]) async throws { _ = try await perform(.discard(prompts)) }

    func recallQueued(clientID: String) async throws { _ = try await perform(.recallQueued(clientID: clientID)) }

    func message(_ prompt: PromptSubmission, toSubagent subagent: Subagent) async throws {
        _ = try await perform(.messageSubagent(subagent.id, prompt))
    }

    func cycleMode(pressing keys: [PaneKey]) async throws -> String? { try await perform(.cycleMode).mode }

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        follow(subagent) { $0.items.map { .reset($0, isComplete: true) } }
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        follow(subagent) { $0.progress }
    }

    private func follow<T: Sendable>(_ subagent: Subagent, extract: @escaping @Sendable (FlockUpdate) -> T?)
        -> AsyncThrowingStream<T, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    repeat {
                        // Without a value the agent is paused, and also a finished subagent is read again.
                        if let value = extract(try await perform(.subagent(subagent))) {
                            continuation.yield(value)
                            if subagent.isFinished { break }
                        }
                        try await Task.sleep(for: .seconds(1))
                    } while !Task.isCancelled
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func interruptAndWithdraw(clientID: String) async throws -> Bool {
        try await FlockClient().perform(.interruptAndWithdraw(session: id.value, clientID: clientID)).withdrawn == true
    }

    func interrupt() async throws {
        _ = try await FlockClient().perform(.interrupt(id.value))
    }

    func setSetting(_ setting: AgentSettingID, to value: String) async throws {
        _ = try await perform(.setting(setting, value))
    }
}

// Chat feeds follow the conversation continuously and subscribe to requests only while visible.
// Both streams share one revision cursor so a new subscriber never triggers a second history transfer.
private actor ChatSource {
    struct Snapshot: Sendable {
        var chat: FlockUpdate.Chat?
        var issue: String?
        var base: UUID?
    }

    private let session: String
    private var latest = Snapshot()
    private var readers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
    private var poller: Task<Void, Never>?

    init(session: String) { self.session = session }

    private var tickers = Set<UUID>()

    func updates(ticking: Bool = false) -> AsyncStream<Snapshot> {
        let key = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { _ in Task { await self.remove(key) } }
        readers[key] = continuation
        if ticking { tickers.insert(key) }
        if latest.chat != nil || latest.issue != nil { continuation.yield(latest) }
        if poller == nil { poller = Task { await poll() } }
        return stream
    }

    private func remove(_ key: UUID) {
        readers[key] = nil
        tickers.remove(key)
        if readers.isEmpty {
            poller?.cancel()
            poller = nil
        }
    }

    private func poll() async {
        let client = FlockClient()
        while !Task.isCancelled {
            do {
                let base = latest.chat?.historyID
                let update = try await client.perform(.chat(session: session, revision: latest.chat?.revision, history: base))
                guard !Task.isCancelled else { return }
                if update.chat != nil || latest.issue != nil {
                    if var chat = update.chat, let changes = chat.changes, var history = latest.chat?.conversation {
                        for change in changes { history.apply(change) }
                        chat.conversation = history
                        latest = Snapshot(chat: chat, base: base)
                    } else {
                        latest = Snapshot(chat: update.chat ?? latest.chat)
                    }
                    for reader in readers.values { reader.yield(latest) }
                } else {
                    for key in tickers { readers[key]?.yield(latest) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if latest.issue != error.localizedDescription {
                    latest.issue = error.localizedDescription
                    for reader in readers.values { reader.yield(latest) }
                }
            }
            let active = latest.issue == nil && latest.chat?.status == "working"
            try? await Task.sleep(for: .milliseconds(active ? 180 : 850))
        }
    }
}
