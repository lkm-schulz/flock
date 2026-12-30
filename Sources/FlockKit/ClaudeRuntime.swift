import AgentKit
import ClaudeKit
import CodexKit
import Darwin
import Foundation
import HerdrKit

actor ClaudeRuntime: AgentRuntime {
    private let binary: String?
    private let trust: ClaudeTrust?
    private let environment: [String: String]
    private var process: Process?
    private var identity: ProcessIdentity?
    private var writer: FileHandle?
    private var reader: Task<Void, Never>?
    private var titles: Task<Void, Never>?
    private var emit: @Sendable (AgentEvent) -> Void = { _ in }
    private var sessionID = ""
    private var starting: AsyncThrowingStream<Void, Error>.Continuation?
    private var stream = ClaudeStream()
    private var feed = ClaudeConversationFeed()
    private var details = ClaudeStatus()
    /// Effort of the last turn in the transcript. Reported only when Claude Code doesn't tell the effort in use.
    private var restoredEffort: Effort?
    private var supportsUsage = false
    private var usageID: String?
    private var busy = false
    /// The queue waits for the next message instead of starting a turn after the running one.
    private var holdsQueue = false
    private var rewinding = false
    private var fileRewind: ClaudeFileRewind?
    private var previewRequest: UUID?
    private(set) var pendingRewind: String?
    private var forkSettings: ForkSettings?
    private var additionalDirectories: [String] = []
    private var newWorktree = false
    private var role: String?
    private var queued: [ClaudePrompt] = [] {
        didSet {
            guard !oldValue.isEmpty || !queued.isEmpty else { return }
            emit(.conversation(.queuedPrompts(queued.map { $0.prompt.queueEntry })))
        }
    }
    private var controls: [String: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var requests: [String: ClaudeControlRequest] = [:]

    init() {
        trust = .current
        binary = nil
        environment = ProcessInfo.processInfo.environment
    }

    init(binary: String, environment: [String: String], trust: ClaudeTrust? = nil) {
        self.trust = trust
        self.binary = binary
        self.environment = environment
    }

    func configureRole(_ name: String) async throws {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.utf8.contains(0) else {
            throw RuntimeError("Invalid Claude Code agent name.")
        }
        role = name
    }

    func configureFolders(_ directories: [String], newWorktree: Bool) async throws {
        additionalDirectories = directories
        self.newWorktree = newWorktree
    }

    func prepareFork(_ settings: ForkSettings) async { forkSettings = settings }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await launch(directory: directory, id: resume ?? UUID().uuidString.lowercased(), restoring: resume != nil, emit: emit)
    }

    // Claude persists a fork only after the first prompt. Keep a private snapshot until then
    // so a restart or a later edit in the original conversation cannot change the fork.
    private nonisolated func snapshot(_ id: String) -> URL {
        transcripts.projectsDirectory.deletingLastPathComponent().appending(path: "flock-forks/\(id).jsonl")
    }

    private nonisolated func savedTranscript(_ id: String) -> URL? {
        transcripts.locate(TranscriptID(session: ClaudeSessionID(rawValue: id)))
    }

    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession {
        guard UUID(uuidString: fork.sessionID) != nil else { throw RuntimeError("Invalid Claude Code session ID.") }
        let source = savedTranscript(fork.sessionID) ?? snapshot(fork.sessionID)
        let data = try Data(contentsOf: source)
        var prefix = data
        if let target = fork.beforePrompt {
            let raw: [Data] = data.split(separator: 10)
            let lines = raw.map { TranscriptParser.line(Data($0)) }
            guard let entry = Transcript(lines: lines).entries.first(where: { $0.id == target }),
                  case .userPrompt = entry.content,
                  let node = lines.first(where: { $0.node?.uuid == target })?.node else {
                throw RuntimeError("The selected prompt is no longer available.")
            }
            // A rewind can leave abandoned turns between the parent and the selected prompt.
            if let parent = node.parent {
                guard let index = lines.firstIndex(where: { $0.node?.uuid == parent }) else {
                    throw RuntimeError("Claude Code history is incomplete.")
                }
                prefix = data.prefix(upTo: raw[index].endIndex)
                prefix.append(10)
            } else {
                prefix = Data()
            }
        }
        let id = UUID().uuidString.lowercased()
        let file = snapshot(id)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if prefix.isEmpty {
            try await startEmpty(directory: directory, previousID: id, emit: emit)
            return ForkedSession(id: id, hasHistory: false)
        }
        try prefix.write(to: file, options: .withoutOverwriting)
        do {
            try await launch(directory: directory, id: id, restoring: true, emit: emit)
            return ForkedSession(id: id, hasHistory: true)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func startEmpty(directory: String, previousID: String, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await launch(directory: directory, id: previousID, restoring: false, emit: emit)
    }

    private func launch(directory: String, id: String, restoring: Bool, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        guard UUID(uuidString: id) != nil else { throw RuntimeError("Invalid Claude Code session ID.") }
        try await OrphanedClaude.stop(session: id)
        guard process == nil else { throw RuntimeError("Claude Code is already running.") }
        let file = snapshot(id)
        let pending = restoring && savedTranscript(id) == nil && FileManager.default.fileExists(atPath: file.path)
        let inherited = pending ? try Data(contentsOf: file) : Data()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: try binary ?? runtimeExecutable("claude"))
        child.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        child.arguments = [
            "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--allow-dangerously-skip-permissions", "--include-partial-messages", "--permission-prompt-tool", "stdio",
        ] + (inherited.isEmpty ? [] : ["--resume", file.path, "--fork-session"])
            + [restoring && !pending ? "--resume" : "--session-id", id]
        if let role { child.arguments?.append(contentsOf: ["--agent", role]) }
        if !additionalDirectories.isEmpty { child.arguments?.append(contentsOf: ["--add-dir"] + additionalDirectories) }
        if newWorktree { child.arguments?.append("--worktree") }
        if let model = forkSettings?.model, model != "default" { child.arguments?.append(contentsOf: ["--model", model]) }
        if let effort = forkSettings?.effort, effort != "auto" { child.arguments?.append(contentsOf: ["--effort", effort]) }
        // Keep the legacy hooks from claiming prompts in a Flock-owned conversation.
        var env = environment.filter { !$0.key.hasPrefix("HERDR_") && $0.key != "CLAUDECODE" }
        env["HERDR_VIEW_DIR"] = FlockPaths.directory.appending(path: "claude-hooks").path
        env["PATH"] = [env["PATH"], child.executableURL?.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
            .compactMap { $0 }.joined(separator: ":")
        env["PWD"] = directory
        env["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] = "1"
        child.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        details = ClaudeStatus()
        restoredEffort = nil
        supportsUsage = false
        usageID = nil
        details.directory(directory)
        details.status.projectDirectory = directory
        details.status.sessionID = id
        feed = ClaudeConversationFeed()
        let updates = restoring ? transcripts.lines(TranscriptID(session: ClaudeSessionID(rawValue: id))) : nil
        if pending {
            let raw: [Data] = inherited.split(separator: 10)
            let lines = raw.map { TranscriptParser.line(Data($0)) }
            emit(.history(restore(lines, emit: emit)))
        } else if let updates { emit(.history(try await history(updates, emit: emit))) }
        else { feed.restore(Transcript(), emit: emit) }
        try Task.checkCancellation()
        // Claude -p skips interactive workspace trust. Recheck at spawn after history loading,
        // including forks, which start independently of the session engine's regular startup.
        if let trust {
            for path in [directory] + additionalDirectories {
                let folder = try ClaudeFolder(path)
                guard folder.path == path, try trust.contains(folder) else {
                    throw RuntimeError("Claude Code folder permission changed. Reconnect to review the folder again.")
                }
            }
        }
        try child.run()
        process = child
        identity = ProcessIdentity(running: child.processIdentifier)
        sessionID = id
        writer = stdin.fileHandleForWriting
        self.emit = emit
        if let updates { followTitles(updates, snapshot: pending ? file : nil) }
        stream = ClaudeStream()
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        starting = signal
        let input = Self.read(stdout.fileHandleForReading, stderr.fileHandleForReading)
        reader = Task { [weak self] in
            for await item in input {
                if Task.isCancelled { return }
                await self?.consume(item)
            }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            signal.finish(throwing: RuntimeError("Claude Code did not respond to initialization."))
        }
        defer { deadline.cancel() }
        do {
            let hook: JSONValue = [
                "matcher": "Bash|EnterWorktree|ExitWorktree|MultiEdit|Edit|Write|NotebookEdit",
                "hookCallbackIds": ["folder"],
            ]
            try write(["type": "control_request", "request_id": "init", "request": [
                "subtype": "initialize", "hooks": ["PostToolUse": [hook]],
            ]])
            for try await _ in ready { return }
            throw CancellationError()
        } catch {
            stop()
            throw error
        }
    }

    private nonisolated var transcripts: FileTranscriptSource {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let config = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appending(path: ".claude")
        return FileTranscriptSource(projectsDirectory: config.appending(path: "projects"))
    }

    /// Transcript of `id`, or the snapshot of a fork before its first prompt; nil when neither file exists.
    nonisolated func transcriptFile(_ id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        let fork = snapshot(id)
        return savedTranscript(id) ?? (FileManager.default.fileExists(atPath: fork.path) ? fork : nil)
    }

    nonisolated func archivedItems(_ id: String) throws -> [ConversationItem] {
        guard UUID(uuidString: id) != nil else { return [] }
        let data = try Data(contentsOf: savedTranscript(id) ?? snapshot(id))
        let lines = data.split(separator: 10).map { TranscriptParser.line(Data($0)) }
        return ClaudeConversation.items(Transcript(lines: lines).entries)
    }

    private func history(
        _ updates: AsyncThrowingStream<TranscriptUpdate, Error>, emit: (AgentEvent) -> Void
    ) async throws -> [(role: String, text: String)] {
        for try await update in updates {
            guard case let .snapshot(lines, true) = update else { continue }
            return restore(lines, emit: emit)
        }
        throw CancellationError()
    }

    private func restore(_ lines: [TranscriptLine], emit: (AgentEvent) -> Void) -> [(role: String, text: String)] {
        let transcript = Transcript(lines: lines)
        feed.restore(transcript, emit: emit)
        details.restoreActivity(transcript.entries)
        details.status.pullRequest = transcript.pullRequest
        details.mode = transcript.permissionMode
        restoredEffort = transcript.effort
        details.status.idleSince = transcript.entries.last?.timestamp
        var tokens: Int?
        for record in lines.reversed().lazy.flatMap({ $0.records }) {
            if case .contextTokens(let count) = record { tokens = count; break }
        }
        details.restore(model: transcript.model, tokens: tokens)
        return messages(in: transcript)
    }

    private func messages(in transcript: Transcript) -> [(role: String, text: String)] {
        return transcript.entries.compactMap { entry in
            switch entry.content {
            case .userPrompt(let prompt): ("user", prompt.text)
            case .assistantText(let text): ("assistant", text)
            case .slashCommand(let name, let args): ("user", args.isEmpty ? name : name + " " + args)
            case .commandOutput(let output): ("system", output.plain)
            case .notice(let notice): ("system", notice.text)
            case .toolCall(let tool): ("tool", tool.name + " " + tool.summary)
            default: nil
            }
        }
    }

    // Claude sends explicit renames over stdio, but writes generated titles only to the transcript.
    private func followTitles(_ updates: AsyncThrowingStream<TranscriptUpdate, Error>, snapshot: URL? = nil) {
        titles?.cancel()
        titles = Task { [weak self] in
            var pending = snapshot
            do {
                for try await update in updates {
                    if let file = pending, update.lines.contains(where: { $0.node != nil }) {
                        try? FileManager.default.removeItem(at: file)
                        pending = nil
                    }
                    guard !Task.isCancelled else { return }
                    for record in update.lines.lazy.flatMap({ $0.records }) {
                        switch record {
                        case .title(let title): await self?.generatedTitle(title)
                        case .pullRequest(let link): await self?.linkedPullRequest(link)
                        default: break
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = "Couldn't read Claude session title: \(error.localizedDescription)"
                await self?.titleWarning(message)
            }
        }
    }

    private func titleWarning(_ message: String) {
        feed.record(.notice(.init(kind: .warning, text: message)), emit: emit)
    }

    private func linkedPullRequest(_ link: PullRequestInfo) {
        guard !Task.isCancelled, details.status.pullRequest != link else { return }
        details.status.pullRequest = link
        emit(.details(details.snapshot()))
    }

    private func generatedTitle(_ title: String) {
        guard !Task.isCancelled else { return }
        feed.title(.title(title), emit: emit)
    }

    func renameSession(to name: String) async throws -> Bool {
        _ = try await control(["subtype": "rename_session", "title": .string(name), "source": "host"])
        return true
    }

    func submit(_ prompt: PromptSubmission) async throws {
        guard !rewinding else { throw RuntimeError("Claude Code is rewinding.") }
        guard starting == nil else { throw RuntimeError("Claude Code is starting.") }
        if prompt.files.isEmpty, let command = SlashCommand(parsing: prompt.text), Provider.claude.handlesLocally(command) {
            try await setting(AgentSettingID(rawValue: command.name), value: command.arguments)
            // Recorded before the new value is reported, so the change shows below its command.
            feed.record(.slashCommand(name: "/" + command.name, arguments: command.arguments), emit: emit)
            emit(.details(details.snapshot()))
            return
        }
        let prepared = try ClaudePrompt(prompt)
        if busy && prompt.delivery != .steer {
            queued.append(prepared)
            holdsQueue = false
        } else { try begin(prepared) }
    }

    private func begin(_ input: ClaudePrompt) throws {
        let id = UUID().uuidString.lowercased()
        try write(["type": "user", "session_id": .string(sessionID), "uuid": .string(id), "parent_tool_use_id": nil,
                   "message": ["role": "user", "content": input.content]])
        pendingRewind = nil
        fileRewind = nil
        holdsQueue = false
        if titles == nil { followTitles(transcripts.lines(TranscriptID(session: ClaudeSessionID(rawValue: sessionID)))) }
        busy = true
        details.status.idleSince = nil
        emit(.details(details.snapshot()))
        if input.prompt.files.isEmpty, let command = SlashCommand(parsing: input.text) {
            feed.record(.slashCommand(name: "/" + command.name, arguments: command.arguments), emit: emit)
            if command.name == "compact" {
                emit(.conversation(.compacting(.init(trigger: .manual, started: Date()))))
            }
        } else {
            let user = UserPrompt(parts: [.typed(input.text)], imagePaths: input.imagePaths, clientID: input.prompt.clientID)
            feed.record(.userPrompt(user), id: id, emit: emit)
        }
        emit(.message(role: "user", text: input.text))
        if requests.isEmpty { emit(.status(.working)) }
    }

    func compactWhileIdle(by deadline: ContinuousClock.Instant) async throws -> Bool {
        try Task.checkCancellation()
        guard !busy, !rewinding, queued.isEmpty, requests.isEmpty,
              SubagentTracker.subagents(in: feed.transcript).allSatisfy(\.isFinished) else { return false }
        guard ContinuousClock.now <= deadline else { return false }
        try await send("/compact")
        return true
    }

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        switch action {
        case let .setting(key, value):
            try await setting(key, value: value)
            emit(.details(details.snapshot()))
        case .cycleMode:
            let cycle = PermissionMode.selectable
            let next = cycle[((cycle.firstIndex(of: details.mode ?? .default) ?? -1) + 1) % cycle.count]
            try await setting(.mode, value: next.rawValue)
            emit(.details(details.snapshot()))
            return FlockUpdate(mode: details.mode?.rawValue)
        case let .rewind(id, lastSeen): try await rewind(before: id, lastSeen: lastSeen)
        case let .fileRewindPreview(id, lastSeen):
            guard !rewinding else { throw RuntimeError("Claude Code is rewinding.") }
            let request = UUID()
            previewRequest = request
            let checkpoint = try await previewFiles(before: id, lastSeen: lastSeen)
            guard previewRequest == request, !rewinding else {
                throw RuntimeError("The rewind selection changed.")
            }
            fileRewind = checkpoint
            var update = FlockUpdate()
            update.fileRewindPreview = checkpoint.preview
            return update
        case let .rewindWithFiles(id, lastSeen, preview):
            try await rewind(before: id, lastSeen: lastSeen, preview: preview)
        case .sendNow(let prompt): try await sendNow(prompt)
        case .stopShell(let id): try await stopShell(id)
        case .stopShells: try await stopShells()
        case .stopSubagent(let id):
            let (agent, taskID) = try resolveSubagent(id)
            if !agent.isFinished {
                try await stopTask(taskID) { feed in
                    feed.agents.contains { $0.id == id && !$0.isFinished }
                }
            }
        case let .messageSubagent(id, prompt):
            let (agent, taskID) = try resolveSubagent(id)
            guard !agent.isFinished, let taskID else { throw RuntimeError("Claude subagent is unavailable.") }
            guard prompt.files.isEmpty else { throw RuntimeError("Claude subagents accept text only.") }
            _ = try await control(["subtype": "send_task_message", "task_id": .string(taskID), "message": .string(prompt.text)])
        case .compact: try await send("/compact")
        case .mcpStatus:
            let reply = try await control(["subtype": "mcp_status"])
            return FlockUpdate(sessionMCP: try SessionMCPServer.claude(reply))
        case .commands: return FlockUpdate(commands: details.commands)
        case .recallQueued(let clientID):
            guard let index = queued.firstIndex(where: { $0.prompt.clientID == clientID }) else {
                throw RuntimeError("The Claude prompt is no longer queued.")
            }
            queued.remove(at: index)
        case .discard(let prompts):
            guard queued.allSatisfy({ $0.prompt.files.isEmpty }),
                  queued.map({ $0.prompt.text }).joined(separator: "\n") == prompts.joined(separator: "\n") else {
                throw RuntimeError("The Claude prompt queue changed.")
            }
            queued.removeAll()
        case let .respond(id, response):
            guard let request = requests[id] else { throw AgentError.requestGone(id: id) }
            try write(request.reply(response))
            resolve(id)
            return FlockUpdate(outcome: .accepted)
        case .subagent(let agent): return try await subagent(agent)
        default: throw AgentError.unsupported("Claude Code action")
        }
        return FlockUpdate()
    }

    static func rewindMessage(_ reason: String?) -> String? {
        switch reason {
        case "target_not_found": "Claude Code can’t rewind to this message. Choose another message."
        case "stale_target": "Claude Code expected the latest message. Reopen Rewind and check the latest prompt."
        case "state_changed", "unseen_later_turn": "The conversation changed. Select the message again to rewind."
        default: nil
        }
    }

    private func previewFiles(before id: String, lastSeen: String) async throws -> ClaudeFileRewind {
        try checkFileTarget(id, lastSeen: lastSeen)
        let reply = try await control(["subtype": "rewind_files", "user_message_id": .string(id), "dry_run": true])
        try checkFileTarget(id, lastSeen: lastSeen)
        return try ClaudeFileRewind(prompt: id, lastSeen: lastSeen, reply: reply)
    }

    private func checkFileTarget(_ id: String, lastSeen: String) throws {
        guard !busy, requests.isEmpty, queued.isEmpty,
              SubagentTracker.subagents(in: feed.transcript).allSatisfy(\.isFinished),
              BackgroundShellTracker.running(in: feed.transcript).isEmpty else {
            throw RuntimeError("Claude Code is busy.")
        }
        let prompts = feed.transcript.entries.filter { if case .userPrompt = $0.content { true } else { false } }
        guard prompts.last?.id == lastSeen, prompts.contains(where: { $0.id == id }) else {
            throw RuntimeError("The conversation changed. Select the message again to rewind.")
        }
    }

    private func rewind(before id: String, lastSeen: String?, preview: FileRewindPreview? = nil) async throws {
        guard !rewinding, !busy, requests.isEmpty, queued.isEmpty else { throw RuntimeError("Claude Code is busy.") }
        guard let entry = feed.transcript.entries.first(where: { $0.id == id }), case .userPrompt = entry.content else {
            throw RuntimeError("The selected prompt is no longer available.")
        }
        previewRequest = nil
        rewinding = true
        defer { rewinding = false }
        if let preview {
            guard let lastSeen, let checkpoint = fileRewind, checkpoint.preview == preview,
                  checkpoint.matches(try await previewFiles(before: id, lastSeen: lastSeen)) else {
                throw RuntimeError("The file preview changed. Reopen Rewind to review the files.")
            }
            try Task.checkCancellation()
            fileRewind = nil
            do {
                let reply = try await control(["subtype": "rewind_files", "user_message_id": .string(id), "dry_run": false])
                try ClaudeFileRewind.validate(reply)
            } catch {
                throw RuntimeError("Some files may have changed. The conversation was kept. \(error.localizedDescription)")
            }
        }
        do {
            try await rewindConversation(before: id, lastSeen: lastSeen)
        } catch {
            guard preview != nil else { throw error }
            throw RuntimeError("Files were restored. Couldn’t confirm the conversation rewind: \(error.localizedDescription)")
        }
        fileRewind = nil
    }

    private func rewindConversation(before id: String, lastSeen: String?) async throws {
        // Claude assumes latest-only without the last seen ID. Reading the tail here could
        // authorize removing a newer prompt the caller never saw.
        var request: [String: JSONValue] = ["subtype": "rewind_conversation", "target_message_uuid": .string(id)]
        if let lastSeen { request["last_seen_user_message_uuid"] = .string(lastSeen) }
        let reply = try await control(.object(request))
        guard reply["rewound"]?.boolValue == true else {
            let reason = reply["reason"]?.stringValue
            throw RuntimeError(Self.rewindMessage(reason) ?? reason ?? "Claude Code declined the rewind.")
        }
        pendingRewind = id
        feed.rewind(before: id, emit: emit)
        details.restoreActivity(feed.transcript.entries)
        emit(.details(details.snapshot()))
        emit(.history(messages(in: feed.transcript)))
    }

    private func sendNow(_ prompt: PromptSubmission?) async throws {
        guard !rewinding else { throw RuntimeError("Claude Code is rewinding.") }
        if let prompt, prompt.files.isEmpty, let command = SlashCommand(parsing: prompt.text), Provider.claude.handlesLocally(command) {
            try await submit(prompt)
            return
        }
        let draft = try prompt.map(ClaudePrompt.init)
        while let next = queued.first {
            try begin(next)
            queued.removeFirst()
        }
        if let draft { try begin(draft) }
    }

    private func stopTask(_ taskID: String?, stillRunning: (ClaudeConversationFeed) -> Bool) async throws {
        guard let taskID, !taskID.isEmpty else { throw RuntimeError("Claude Code hasn’t reported a task ID yet.") }
        // Only task_notification establishes whether the task stopped or completed before the request.
        _ = try await control(["subtype": "stop_task", "task_id": .string(taskID)])
        let deadline = ContinuousClock.now + .seconds(2)
        while stillRunning(feed) {
            guard ContinuousClock.now < deadline else {
                throw RuntimeError("Claude Code did not confirm that task \(taskID) ended.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func stopShell(_ id: String) async throws {
        guard let shell = feed.shells.first(where: { $0.id == id && $0.isRunning }) else { return }
        try await stopTask(feed.startedTasks[id] ?? shell.taskID) { feed in
            feed.shells.contains { $0.id == id && $0.isRunning }
        }
    }

    private func stopShells() async throws {
        // Each control request has its own deadline. A slow or rejected stop must not block the rest.
        let failures = await withTaskGroup(of: String?.self) { group in
            for shell in feed.shells where shell.isRunning {
                group.addTask {
                    do {
                        try await self.stopShell(shell.id)
                        return nil
                    } catch {
                        return "\(shell.title): \(error.localizedDescription)"
                    }
                }
            }
            var failures: [String] = []
            for await failure in group {
                if let failure { failures.append(failure) }
            }
            return failures
        }
        if !failures.isEmpty { throw RuntimeError(failures.joined(separator: "\n")) }
    }

    private func resolveSubagent(_ id: String) throws -> (Subagent, String?) {
        guard let current = SubagentTracker.subagents(in: feed.transcript).first(where: { $0.id == id }) else {
            throw RuntimeError("Unknown Claude subagent.")
        }
        let session = ClaudeSessionID(rawValue: sessionID)
        let taskID = feed.startedTasks[id] ?? current.agentID ?? transcripts.subagentID(session: session, toolUseID: current.id)
        return (current, taskID)
    }

    private func subagent(_ agent: Subagent) async throws -> FlockUpdate {
        let session = ClaudeSessionID(rawValue: sessionID)
        guard let id = try resolveSubagent(agent.id).1, !id.contains("/") else { return FlockUpdate(items: [], progress: SubagentProgress()) }
        // A missing file produces an empty first snapshot. Never follow the stream after the full snapshot.
        for try await update in transcripts.lines(TranscriptID(session: session, subagent: id)) {
            guard case let .snapshot(lines, true) = update else { continue }
            var activity = SubagentActivity()
            for line in lines { activity.apply(line.records) }
            let progress = SubagentProgress(toolCount: activity.toolCount, lastTool: activity.lastTool.map {
                .init(name: $0.name, summary: $0.summary)
            }, contextTokens: activity.contextTokens)
            return FlockUpdate(items: ClaudeConversation.items(Transcript(lines: lines).entries), progress: progress)
        }
        throw CancellationError()
    }

    /// Changes a setting; the caller emits the new details.
    private func setting(_ key: AgentSettingID, value: String) async throws {
        switch key {
        case .model:
            let reply = try await control(["subtype": "set_model", "model": .string(value)])
            details.model = reply["model"]?.stringValue ?? value
        case .mode:
            guard let mode = PermissionMode(rawValue: value == "manual" ? "default" : value) else {
                throw RuntimeError("Invalid Claude permission mode.")
            }
            let reply = try await control(["subtype": "set_permission_mode", "mode": .string(mode.rawValue)])
            details.mode = reply["mode"]?.stringValue.flatMap(PermissionMode.init) ?? mode
        case .effort:
            guard let effort = Effort(rawValue: value) else { throw RuntimeError("Invalid Claude effort.") }
            _ = try await control(["subtype": "apply_flag_settings", "settings": ["effortLevel": effort == .auto ? .null : .string(value)]])
            details.effort = effort
        default: throw AgentError.unsupported(key.rawValue)
        }
    }

    func interrupt() async throws {
        _ = try await control(["subtype": "interrupt"])
    }

    var agentProcesses: AgentProcesses {
        get throws {
            guard process?.isRunning == true, let identity else { throw RuntimeError("Claude Code process not found") }
            return AgentProcesses(shared: false, processes: [identity])
        }
    }

    func postInterrupt() async throws -> @Sendable () async throws -> Void {
        // The call can wait behind a write that a suspended agent doesn't read.
        try Task.checkCancellation()
        let interrupt = try post(["subtype": "interrupt"])
        holdsQueue = true
        // Subagents in the background outlive the turn.
        let stops = try feed.agents.filter { !$0.isFinished }.map { agent in
            let task = (try? resolveSubagent(agent.id))?.1
            return (agent, try task.map { try post(["subtype": "stop_task", "task_id": .string($0)]) })
        }
        return { [self] in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { _ = try await self.reply(interrupt) }
                for (agent, stop) in stops { group.addTask { try await self.confirmStop(of: agent, stop) } }
                var failure: (any Error)?
                while let result = await group.nextResult() {
                    if case .failure(let error) = result { failure = failure ?? error }
                }
                if let failure { throw failure }
            }
        }
    }

    /// A stop can fail because the subagent finished meanwhile, for example with the interrupted turn.
    private func confirmStop(of agent: Subagent, _ stop: PostedControl?) async throws {
        var problem = "Claude Code hasn’t reported a task ID yet"
        if let stop {
            problem = "Claude Code did not confirm the stop"
            do { _ = try await reply(stop) } catch { problem = error.localizedDescription }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while feed.agents.contains(where: { $0.id == agent.id && !$0.isFinished }) {
            guard ContinuousClock.now < deadline else { throw RuntimeError("Subagent \(agent.description): \(problem)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func control(_ request: JSONValue) async throws -> JSONValue {
        try await reply(post(request))
    }

    private struct PostedControl: Sendable {
        let id: String
        let replies: AsyncThrowingStream<JSONValue, Error>
        let sink: AsyncThrowingStream<JSONValue, Error>.Continuation
    }

    private func post(_ request: JSONValue) throws -> PostedControl {
        let id = UUID().uuidString
        let (stream, sink) = AsyncThrowingStream<JSONValue, Error>.makeStream()
        controls[id] = sink
        do {
            try write(["type": "control_request", "request_id": .string(id), "request": request])
        } catch {
            controls[id] = nil
            throw error
        }
        return PostedControl(id: id, replies: stream, sink: sink)
    }

    private func reply(_ posted: PostedControl) async throws -> JSONValue {
        let (id, stream, sink) = (posted.id, posted.replies, posted.sink)
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            sink.finish(throwing: RuntimeError("Claude Code did not acknowledge the request."))
        }
        defer {
            deadline.cancel()
            controls[id] = nil
        }
        for try await reply in stream { return reply }
        throw CancellationError()
    }

    private func write(_ object: JSONValue) throws {
        guard let writer, process?.isRunning == true else { throw RuntimeError("Claude Code is disconnected.") }
        var line = try object.data()
        line.append(10)
        try writer.write(contentsOf: line)
    }

    func answer(id: String, choice: String) throws {
        guard let pending = requests[id] else { throw RuntimeError("This Claude Code request has expired.") }
        guard case var .permission(request) = pending else { throw RuntimeError("Answer the MCP request in Flock.") }
        if let result = try request.answer(choice) {
            try write(result)
            resolve(id)
        } else {
            requests[id] = nil
            emit(.resolved(id))
            request.hook.id = UUID().uuidString
            present(.permission(request))
        }
    }

    private func resolve(_ id: String) {
        requests[id] = nil
        emit(.resolved(id))
        publishRequests()
        if requests.isEmpty { emit(.status(.working)) }
    }

    private func publishRequests() {
        emit(.cards(requests.values.map(\.card).sorted { $0.created < $1.created }))
    }

    private func present(_ request: ClaudeControlRequest) {
        let id = request.card.id
        requests[id] = request
        publishRequests()
        switch request {
        case let .permission(permission):
            emit(.request(id: id, prompt: permission.prompt, choices: permission.choices))
        case .elicitation:
            emit(.request(id: id, prompt: "Answer the MCP request in Flock.", choices: []))
        }
        emit(.status(.blocked))
    }

    private func consume(_ item: Input) {
        guard process != nil else { return }
        do {
            switch item {
            case .ended(let detail): throw RuntimeError("Claude Code disconnected. " + detail)
            case .line(let data):
                let object = try JSONValue.parse(data)
                try accept(object)
            }
        } catch {
            if let starting { starting.finish(throwing: error) } else { emit(.failure(error.localizedDescription)) }
            stop()
        }
    }

    private func refreshUsage() {
        guard supportsUsage else { return }
        // A late reply from a previous turn must not overwrite newer usage.
        let id = UUID().uuidString
        usageID = id
        // Older CLIs may reject this optional request. Never delay a prompt or scan other transcripts.
        try? write(["type": "control_request", "request_id": .string(id),
                    "request": ["subtype": "get_usage", "skip_behaviors": true]])
    }

    // Claude enters the worktree before initialize, but the reply omits the path.
    // WorktreeCreate hooks can put the checkout outside the project.
    private func worktreeDirectory() throws -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard let process, process.isRunning,
              proc_pidinfo(process.processIdentifier, PROC_PIDVNODEPATHINFO, 0, &info, size) == size,
              let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path, { bytes -> String? in
                  guard let end = bytes.firstIndex(of: 0) else { return nil }
                  return String(bytes: bytes[..<end], encoding: .utf8)
              }),
              path != details.status.projectDirectory, GitStatus.linkedWorktree(in: path) != nil else {
            throw RuntimeError("Couldn't start Claude Code: unable to verify the new Git worktree.")
        }
        return path
    }

    private func accept(_ object: JSONValue) throws {
        if object["parent_tool_use_id"]?.stringValue != nil,
           ["assistant", "user", "stream_event", "result"].contains(object["type"]?.stringValue) { return }
        switch object["type"]?.stringValue {
        case "control_response":
            guard let response = object["response"] else { return }
            guard let id = response["request_id"]?.stringValue else { return }
            let initial = id == "init"
            let reply = response["response"] ?? .object([:])
            if response["subtype"]?.stringValue == "error" {
                let reason = response["error"]?.stringValue ?? "Claude Code rejected the request."
                if initial { throw RuntimeError(reason) }
                if id == "settings" {
                    details.effort = details.effort ?? restoredEffort
                    emit(.details(details.snapshot()))
                }
                if id == usageID {
                    supportsUsage = false
                    usageID = nil
                }
                controls[id]?.finish(throwing: RuntimeError(reason))
            } else if initial {
                if newWorktree {
                    let path = try worktreeDirectory()
                    details.directory(path)
                    details.status.projectDirectory = path
                    emit(.worktreeDirectory(path))
                    newWorktree = false
                }
                // Claude accepts unknown --agent names without an initialization error.
                if let role, reply["agents"]?.arrayValue?.contains(where: { $0["name"]?.stringValue == role }) != true {
                    throw RuntimeError("Claude Code agent unavailable: \(role)")
                }
                details.initialize(reply)
                if reply["models"] == nil { details.effort = restoredEffort }
                emit(.details(details.snapshot()))
                emit(.identity(sessionID))
                if reply["models"] != nil {
                    try write(["type": "control_request", "request_id": "settings", "request": ["subtype": "get_settings"]])
                    supportsUsage = true
                    refreshUsage()
                }
                if requests.isEmpty { emit(.status(.idle)) }
                starting?.yield(())
                starting?.finish()
                starting = nil
            } else if id == "settings" {
                details.settings(reply)
                details.effort = details.effort ?? restoredEffort
                emit(.details(details.snapshot()))
            } else if id == usageID {
                usageID = nil
                details.usage(reply)
                emit(.details(details.snapshot()))
            } else {
                controls[id]?.yield(reply)
                controls[id]?.finish()
            }
        case "control_request":
            guard let id = object["request_id"]?.stringValue, let request = object["request"] else {
                throw RuntimeError("Invalid Claude Code control request.")
            }
            if request["subtype"] == "hook_callback", request["callback_id"] == "folder",
               let input = request["input"], input["hook_event_name"] == "PostToolUse" {
                try write(["type": "control_response", "response": [
                    "subtype": "success", "request_id": .string(id), "response": .object([:]),
                ]])
                details.postToolUse(input)
                emit(.details(details.snapshot()))
            } else if let permission = ClaudePermission(id: id, request: request, session: sessionID) {
                present(.permission(permission))
            } else if request["subtype"] == "elicitation" {
                if let elicitation = ClaudeControlRequest.elicitation(id: id, request: request, session: sessionID) {
                    present(elicitation)
                } else {
                    try write(ClaudeControlRequest.response(id: id, body: ["action": "decline"]))
                    feed.record(.notice(.init(kind: .warning, text: "Flock declined an unsupported MCP request.")), emit: emit)
                }
            } else {
                try write(["type": "control_response", "response": ["subtype": "error", "request_id": .string(id),
                                                                   "error": "Unsupported control request"]])
            }
        case "control_cancel_request":
            if let id = requests.first(where: { $0.value.id == object["request_id"]?.stringValue })?.key {
                resolve(id)
            }
        case "result":
            let lastEntry = busy ? feed.transcript.entries.last?.content : nil
            clearRequests()
            feed.finish(emit: emit)
            busy = false
            let elapsed = object["duration_ms"]?.intValue ?? 0
            details.status.durationMilliseconds = (details.status.durationMilliseconds ?? 0) + elapsed
            details.consume(object)
            emit(.details(details.snapshot()))
            let result = object["result"]?.stringValue
            if object["is_error"]?.boolValue == true {
                let errors = object["errors"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let reason = Self.failureReason(errors) ?? Self.failureReason([result ?? ""])
                // The failed result can repeat a notice already delivered in the same turn.
                if case let .notice(notice) = lastEntry,
                   (notice.kind == .interrupted && reason == nil)
                    || (stream.hasAPIError && notice.kind == .apiError && (reason == nil || reason == notice.text)) {
                    emit(.message(role: "system", text: notice.text))
                } else {
                    let message = reason ?? "Claude Code ended the turn with an error."
                    if starting != nil { throw RuntimeError(message) }
                    emit(.message(role: "system", text: message))
                    let notice = Notice(kind: message.contains("Interrupted") ? .interrupted : .apiError, text: message)
                    feed.record(.notice(notice), emit: emit)
                }
            } else if !stream.hasReply, let result, !result.isEmpty {
                emit(.message(role: "assistant", text: result))
                feed.record(.assistantText(result), emit: emit)
            }
            stream = ClaudeStream()
            if object["is_error"]?.boolValue != true { feed.record(.turnEnded(durationMilliseconds: elapsed), emit: emit) }
            if queued.isEmpty || holdsQueue {
                emit(.status(.done))
                refreshUsage()
            } else { try begin(queued.removeFirst()) }
        case "system":
            if object["subtype"] == "init" {
                // Claude also starts turns without a new prompt, and every turn begins with `init`.
                if starting == nil, !busy {
                    busy = true
                    details.status.idleSince = nil
                    if requests.isEmpty { emit(.status(.working)) }
                }
            }
            if object["subtype"]?.stringValue == "init", let value = object["session_id"]?.stringValue,
               value != sessionID, UUID(uuidString: value) != nil {
                sessionID = value
                details.status.sessionID = value
                emit(.identity(value))
                followTitles(transcripts.lines(TranscriptID(session: ClaudeSessionID(rawValue: value))))
            }
            try feed.receive(object, emit: emit)
            details.consume(object)
            emit(.details(details.snapshot()))
        case "stream_event":
            stream.consume(object) { event in
                emit(event)
                feed.partial(event, emit: emit)
            }
        case "assistant", "user", "rate_limit_event":
            stream.consume(object, emit: emit)
            try feed.receive(object, emit: emit)
            details.consume(object)
            emit(.details(details.snapshot()))
        default: break
        }
    }

    private func clearRequests() {
        for id in requests.keys { emit(.resolved(id)) }
        requests.removeAll()
        publishRequests()
    }

    func stop() {
        fileRewind = nil
        starting?.finish(throwing: CancellationError())
        starting = nil
        for sink in controls.values { sink.finish(throwing: RuntimeError("Claude Code disconnected.")) }
        controls.removeAll()
        queued.removeAll()
        busy = false
        titles?.cancel()
        titles = nil
        reader?.cancel()
        reader = nil
        clearRequests()
        try? writer?.close()
        writer = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        emit = { _ in }
    }

    func close() async {
        let child = process
        stop()
        await child?.waitForAgentExit()
    }

    private enum Input: Sendable {
        case line(Data)
        case ended(String)
    }

    private static func failureReason(_ entries: [String]) -> String? {
        let reason = entries.flatMap { $0.components(separatedBy: "\n") }
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("[ede_diagnostic]") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? nil : reason
    }

    private static func read(_ stdout: FileHandle, _ stderr: FileHandle) -> AsyncStream<Input> {
        let (stream, input) = AsyncStream<Input>.makeStream()
        let diagnostics = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stderr.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                diagnostics.continuation.finish()
            } else {
                diagnostics.continuation.yield(data.suffix(2048))
            }
        }
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = stdout.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    if end > buffer.startIndex { input.yield(.line(buffer.prefix(upTo: end))) }
                    buffer.removeSubrange(...end)
                }
            }
            Task {
                var reason = ""
                for await data in diagnostics.stream { reason = String(decoding: data, as: UTF8.self) }
                input.yield(.ended(reason.trimmingCharacters(in: .whitespacesAndNewlines)))
                input.finish()
            }
        }
        return stream
    }
}
