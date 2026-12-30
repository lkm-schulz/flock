import AgentKit
import CodexKit
import Foundation

actor CodexRuntime: AgentRuntime {
    private let client: CodexClient
    nonisolated var versionNotice: String? { client.isConnected ? client.versionMismatch : nil }
    private let dismissalsURL: URL?
    private let home: URL?
    private var thread: CodexThreadCore?
    private var forkSettings: ForkSettings?
    private var additionalDirectories: [String] = []
    private var tasks: [Task<Void, Never>] = []
    private var conversation = Conversation()
    private var requests: [String: CodexRequest] = [:]
    private var emit: @Sendable (AgentEvent) -> Void = { _ in }
    private var stopped = false
    private var attached = false
    private var lastActivity: SessionActivity?

    init() {
        let home = CodexHome.defaultURL
        self.home = home
        dismissalsURL = FlockPaths.directory.appending(path: "codex-dismissals.json")
        let daemon = CodexDaemon(codexHome: home)
        client = CodexClient(
            transport: UnixWebSocketTransport(codexHome: home), clientName: "flock", clientTitle: "Flock",
            orphanedDaemon: daemon.runningPID
        )
    }

    init(client: CodexClient, dismissalsURL: URL? = nil) {
        self.dismissalsURL = dismissalsURL
        self.client = client
        home = nil
    }

    deinit { client.stop() }

    func startEmpty(directory: String, previousID: String, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        // Codex creates the resumable rollout only after the first turn.
        try await start(directory: directory, resume: nil, emit: emit)
    }

    func configureFolders(_ directories: [String], newWorktree: Bool) async throws {
        guard !newWorktree else { throw AgentError.unsupported("Creating worktrees") }
        additionalDirectories = directories
    }

    func prepareFork(_ settings: ForkSettings) async { forkSettings = settings }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await launch(directory: directory, resume: resume, fork: nil, emit: emit)
    }

    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession {
        try await launch(directory: directory, resume: nil, fork: fork, emit: emit)
    }

    @discardableResult
    private func launch(
        directory: String, resume: String?, fork: SessionFork?, emit: @escaping @Sendable (AgentEvent) -> Void
    ) async throws -> ForkedSession {
        guard !stopped, thread == nil else { throw RuntimeError("Codex session already started or closed.") }
        if let home { try await Self.startDaemon(home: home) }
        // Codex replaces all runtime roots, including the default working directory.
        let roots = additionalDirectories.isEmpty ? [] : [directory] + additionalDirectories
        let core: CodexThreadCore
        let hasHistory: Bool
        if let fork {
            (core, hasHistory) = try await client.forkThread(
                directory: directory, source: fork.sessionID, beforePrompt: fork.beforePrompt, dismissalsURL: dismissalsURL,
                workspaceRoots: roots, model: forkSettings?.model, effort: forkSettings?.effort, configured: { emit(.settingsLoaded) }
            )
        } else {
            hasHistory = resume != nil
            core = try await client.nativeThread(directory: directory, resume: resume, dismissalsURL: dismissalsURL,
                                                 workspaceRoots: roots, model: forkSettings?.model, effort: forkSettings?.effort,
                                                 configured: { emit(.settingsLoaded) })
        }
        guard !stopped else { throw CancellationError() }
        thread = core
        self.emit = emit
        emit(.identity(core.threadID))
        let updates = core.conversation()
        let details = core.status()
        let pending = core.requests()
        let events = client.events()
        tasks = [
            Task { [weak self] in
                for await status in details {
                    emit(.details(status))
                    await self?.activityChanged()
                }
            },
            Task { [weak self] in
                do {
                    for try await update in updates { await self?.receive(update) }
                } catch {
                    if !Task.isCancelled { emit(.failure(error.localizedDescription)) }
                }
            },
            Task { [weak self] in
                for await list in pending { await self?.reconcile(list) }
            },
            Task { [weak self] in
                for await event in events { await self?.connection(event) }
            },
        ]
        return ForkedSession(id: core.threadID, hasHistory: hasHistory)
    }

    /// Starts the shared app-server daemon unless one listens.
    static func startDaemon(home: URL) async throws {
        guard !FileManager.default.fileExists(atPath: UnixWebSocketTransport.socketURL(codexHome: home).path) else { return }
        guard CodexDaemon(codexHome: home).runningPID() == nil else {
            throw RuntimeError("The Codex daemon lost its connection. Restart it before opening this session.")
        }
        let result = try await CodexDaemon.runCodex(["app-server", "daemon", "start"], ["CODEX_HOME": home.path])
        guard result.status == 0 else { throw RuntimeError("Couldn’t start Codex: \(result.output)") }
    }

    func stop() {
        stopped = true
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        thread = nil
        requests.removeAll()
        emit = { _ in }
        client.stop()
    }

    static func isControl(_ text: String) -> Bool {
        guard let command = SlashCommand(parsing: text) else { return false }
        return CodexThreadCore.nativeControl(command)
    }

    private func subagent(_ id: String) throws -> Subagent {
        guard let current = conversation.subagents.first(where: { $0.id == id }) else {
            throw RuntimeError("Unknown Codex subagent.")
        }
        return current
    }

    func compactWhileIdle(by deadline: ContinuousClock.Instant) async throws -> Bool {
        guard let thread, try await thread.queueIsEmpty() else { return false }
        try Task.checkCancellation()
        guard attached, client.isConnected, requests.isEmpty, conversation.compacting == nil,
              conversation.queuedPrompts.isEmpty, conversation.subagents.allSatisfy(\.isFinished),
              thread.activeTurnID == nil, thread.nativeActivity.map({ $0.phase == .idle && !$0.awaitsUser }) ?? true
        else { return false }
        guard ContinuousClock.now <= deadline else { return false }
        try await thread.compact()
        return true
    }

    func refreshStatus() async throws {
        guard let thread, attached, client.isConnected else { throw RuntimeError("Codex is disconnected.") }
        try await thread.refreshStatus()
    }

    func validateHandoff() async throws {
        guard let thread, attached, client.isConnected else { throw RuntimeError("Codex is disconnected.") }
        guard try await thread.queueIsEmpty() else { throw RuntimeError("Send or remove the queued messages before switching to the CLI") }
        try await thread.refreshStatus()
    }

    func unload() async throws {
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        guard try await thread.queueIsEmpty() else { throw RuntimeError("Send or remove the queued messages before reloading") }
        try await thread.unload()
    }

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        switch action {
        case let .setting(id, value): try await thread.setSetting(id, to: value)
        case let .respond(id, response):
            guard let card = requests[id] else { throw AgentError.requestGone(id: id) }
            return FlockUpdate(outcome: try await thread.respond(to: id, with: card.validated(response)))
        case .rewind(let id, _): try await thread.rewind(beforePrompt: id)
        case .fileRewindPreview, .rewindWithFiles: throw AgentError.unsupported("File rewind")
        case let .shellCommand(command, directory):
            guard attached, requests.isEmpty else { throw RuntimeError("Codex is busy or disconnected.") }
            try await thread.runShellCommand(command, directory: directory)
        case .compact: try await thread.compact()
        case let .subagent(agent):
            let (items, progress) = await thread.subagentSnapshot(try subagent(agent.id))
            return FlockUpdate(items: items, progress: progress)
        case .stopSubagent(let id):
            var update = FlockUpdate()
            update.shells = try await thread.interrupt(subagent: subagent(id))
            return update
        case let .stopSubagentShells(id, shells): try await thread.stopShells(shells, of: subagent(id))
        case .stopShell(let id): try await thread.stopBackgroundShell(id)
        case .stopShells: try await thread.stopBackgroundShells()
        case .recallQueued(let clientID): try await thread.recallQueued(clientID: clientID)
        case .discard(let prompts): try await thread.discardQueuedPrompts(matching: prompts)
        case .sendNow(let prompt):
            if let prompt { try await submit(prompt, immediately: true) }
            else { try await thread.sendNow(nil) }
        case .cycleMode: return FlockUpdate(mode: try await thread.cycleCollaborationMode())
        case .mcpStatus:
            let servers = try await thread.mcpServers(verbose: true)
            return FlockUpdate(sessionMCP: try SessionMCPServer.codex(servers))
        case .commands: return FlockUpdate(commands: await thread.nativeCommands())
        case .messageSubagent: throw AgentError.unsupported("Messaging Codex subagents")
        }
        return FlockUpdate()
    }

    func submit(_ prompt: PromptSubmission) async throws {
        try await submit(prompt, immediately: false)
    }

    private func submit(_ prompt: PromptSubmission, immediately: Bool) async throws {
        let text = prompt.text
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        if prompt.files.isEmpty, let command = SlashCommand(parsing: text) {
            switch command.name {
            case "stop", "clean":
                guard command.arguments.isEmpty else { throw RuntimeError("Use /stop without arguments to stop all shells.") }
                return try await thread.stopBackgroundShells()
            case "compact" where !command.arguments.isEmpty:
                throw RuntimeError("Codex does not accept compaction instructions.")
            case "rewind" where command.arguments.isEmpty:
                guard let prompt = conversation.items.last(where: { if case .userPrompt = $0.content { true } else { false } }) else {
                    throw RuntimeError("No Codex prompt to rewind.")
                }
                return try await thread.rewind(beforePrompt: prompt.id)
            case "effort", "permissions":
                guard !command.arguments.isEmpty else { throw RuntimeError("Specify a value for /\(command.name).") }
                let setting = command.name == "permissions" ? .mode : AgentSettingID(rawValue: command.name)
                return try await thread.setSetting(setting, to: command.arguments)
            case "default":
                try await thread.setSetting("collaboration", to: command.name)
                if !command.arguments.isEmpty {
                    var next = prompt
                    next.text = command.arguments
                    if immediately { try await thread.sendNow(next) }
                    else { try await thread.send(next) }
                }
                return
            default: break
            }
        }
        try await thread.submitNative(prompt, immediately: immediately)
    }

    func renameSession(to name: String) async throws -> Bool {
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        try await thread.rename(to: name)
        return true
    }

    func interrupt() async throws {
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        try await thread.interrupt()
    }

    var agentProcesses: AgentProcesses {
        get throws {
            guard let home else { throw RuntimeError("No Codex home folder") }
            let processes = CodexDaemon(codexHome: home).runningProcesses()
            guard !processes.isEmpty else {
                throw RuntimeError("No running Codex daemon recorded in \(home.path)")
            }
            return AgentProcesses(shared: true, processes: processes)
        }
    }

    func postInterrupt() async throws -> @Sendable () async throws -> Void {
        guard let thread else { throw RuntimeError("Codex is disconnected.") }
        return try await thread.postInterrupt()
    }

    func answer(id: String, choice: String) async throws {
        guard let thread, var card = requests.values.first(where: { $0.id == id }) else {
            throw AgentError.requestGone(id: id)
        }
        if let response = try card.answer(choice) {
            _ = try await thread.respond(to: card.request.id, with: response)
        } else {
            requests[card.request.id] = card
            emit(.resolved(id))
            emit(card.event)
        }
    }

    private func reconcile(_ pending: [AgentRequest]) {
        emit(.cards(pending.map { CodexRequest($0).displayed }))
        // A different client can answer part of a question group without changing the request ID.
        let incoming = Set(pending)
        for (key, card) in requests where !incoming.contains(card.request) {
            requests[key] = nil
            if card.request.blocksTurn { emit(.resolved(card.id)) }
        }
        for request in pending where requests[request.id] == nil {
            let card = CodexRequest(request)
            requests[request.id] = card
            if request.blocksTurn { emit(card.event) }
        }
        updateStatus()
    }

    private func connection(_ event: CodexClient.Event) {
        switch event {
        case .connected: updateStatus()
        case let .disconnected(reason):
            attached = false
            emit(.failure(reason))
        default: break
        }
    }

    private func activityChanged() {
        guard thread?.nativeActivity != lastActivity else { return }
        updateStatus()
    }

    private func updateStatus() {
        guard let thread, client.isConnected, attached else { return }
        let activity = thread.nativeActivity
        lastActivity = activity
        if activity?.awaitsUser == true || requests.values.contains(where: { $0.request.blocksTurn }) {
            emit(.status(.blocked))
        } else if conversation.compacting != nil || (activity.map { $0.phase != .idle } ?? (thread.activeTurnID != nil)) {
            emit(.status(.working))
        } else {
            emit(conversation.items.isEmpty ? .status(.idle) : .idleWithHistory)
        }
    }

    private func receive(_ update: ConversationUpdate) {
        conversation.apply(update)
        emit(.conversation(update))
        if case let .reset(items, complete) = update, complete || !items.isEmpty { attached = true }
        switch update {
        case .appendText, .reset([], false), .title, .subagents, .backgroundShells: return
        default: updateStatus()
        }
    }
}

struct CodexRecovery {
    let daemon: any CodexDaemonControl
    let socket: URL

    init(home: URL, daemon: (any CodexDaemonControl)? = nil) {
        self.daemon = daemon ?? CodexDaemon(codexHome: home)
        socket = UnixWebSocketTransport.socketURL(codexHome: home)
    }

    var orphanedPID: Int32? {
        guard !FileManager.default.fileExists(atPath: socket.path) else { return nil }
        return daemon.runningPID()
    }

    func restart(pid: Int32) async throws {
        guard orphanedPID == pid else { throw RuntimeError("Codex daemon changed. Refresh before restarting.") }
        try await daemon.restart()
    }
}
