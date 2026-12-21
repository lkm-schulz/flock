import AgentKit
import ClaudeKit
import Foundation
import HerdrKit

actor ClaudeRuntime: AgentRuntime {
    private let binary: String?
    private let environment: [String: String]
    private var process: Process?
    private var writer: FileHandle?
    private var reader: Task<Void, Never>?
    private var titles: Task<Void, Never>?
    private var emit: @Sendable (AgentEvent) -> Void = { _ in }
    private var sessionID = ""
    private var starting: AsyncThrowingStream<Void, Error>.Continuation?
    private var stream = ClaudeStream()
    private var feed = ClaudeConversationFeed()
    private var details = ClaudeStatus()
    private var supportsUsage = false
    private var usageID: String?
    private var busy = false
    private var rewinding = false
    private(set) var pendingRewind: String?
    private var forkSettings: ForkSettings?
    private var supportsSendNow = false
    private var queued: [ClaudePrompt] = []
    private var controls: [String: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var requests: [String: ClaudePermission] = [:]

    init() {
        binary = nil
        environment = ProcessInfo.processInfo.environment
    }

    init(binary: String, environment: [String: String]) {
        self.binary = binary
        self.environment = environment
    }

    func prepareFork(_ settings: ForkSettings) async { forkSettings = settings }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await launch(directory: directory, id: resume ?? UUID().uuidString.lowercased(), restoring: resume != nil, emit: emit)
    }

    // Claude persists a fork only after the first prompt. Keep a private snapshot until then
    // so a restart or a later edit in the original conversation cannot change the fork.
    private func snapshot(_ id: String) -> URL {
        transcripts.projectsDirectory.deletingLastPathComponent().appending(path: "flock-forks/\(id).jsonl")
    }

    private func savedTranscript(_ id: String) -> URL? {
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
        guard process == nil else { throw RuntimeError("Claude Code is already running.") }
        guard UUID(uuidString: id) != nil else { throw RuntimeError("Invalid Claude Code session ID.") }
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
        if let model = forkSettings?.model, model != "default" { child.arguments?.append(contentsOf: ["--model", model]) }
        if let effort = forkSettings?.effort, effort != "auto" { child.arguments?.append(contentsOf: ["--effort", effort]) }
        // Keep the legacy hooks from claiming prompts in a Flock-owned conversation.
        var env = environment.filter { !$0.key.hasPrefix("HERDR_") && $0.key != "CLAUDECODE" }
        env["HERDR_VIEW_DIR"] = FlockPaths.directory.appending(path: "claude-hooks").path
        env["PATH"] = [env["PATH"], child.executableURL?.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
            .compactMap { $0 }.joined(separator: ":")
        env["PWD"] = directory
        child.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        details = ClaudeStatus()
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
        try child.run()
        process = child
        sessionID = id
        writer = stdin.fileHandleForWriting
        self.emit = emit
        if let updates { followTitles(updates, snapshot: pending ? file : nil) }
        stream = ClaudeStream()
        supportsSendNow = false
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
            try write(["type": "control_request", "request_id": "init", "request": ["subtype": "initialize"]])
            for try await _ in ready { return }
            throw CancellationError()
        } catch {
            stop()
            throw error
        }
    }

    private var transcripts: FileTranscriptSource {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let config = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appending(path: ".claude")
        return FileTranscriptSource(projectsDirectory: config.appending(path: "projects"))
    }

    func archivedItems(_ id: String) throws -> [ConversationItem] {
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
        details.status.pullRequest = transcript.pullRequest
        details.model = transcript.model
        details.mode = transcript.permissionMode
        details.effort = transcript.effort
        details.status.idleSince = transcript.entries.last?.timestamp
        for record in lines.reversed().lazy.flatMap({ $0.records }) {
            if case .contextTokens(let tokens) = record { details.status.contextTokens = tokens; break }
        }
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
            feed.record(.slashCommand(name: "/" + command.name, arguments: command.arguments), emit: emit)
            return
        }
        let prepared = try ClaudePrompt(prompt)
        if busy { queued.append(prepared) }
        else { try begin(prepared) }
    }

    private func begin(_ input: ClaudePrompt) throws {
        let id = UUID().uuidString.lowercased()
        try write(["type": "user", "session_id": .string(sessionID), "uuid": .string(id), "parent_tool_use_id": nil,
                   "message": ["role": "user", "content": input.content]])
        pendingRewind = nil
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

    func compactWhileIdle() async throws -> Bool {
        try Task.checkCancellation()
        guard !busy, !rewinding, queued.isEmpty, requests.isEmpty,
              SubagentTracker.subagents(in: feed.transcript).allSatisfy(\.isFinished) else { return false }
        try await send("/compact")
        return true
    }

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        switch action {
        case let .setting(key, value): try await setting(key, value: value)
        case .cycleMode:
            let cycle = PermissionMode.selectable
            let next = cycle[((cycle.firstIndex(of: details.mode ?? .default) ?? -1) + 1) % cycle.count]
            try await setting(.mode, value: next.rawValue)
            return FlockUpdate(mode: details.mode?.rawValue)
        case let .rewind(id, lastSeen): try await rewind(before: id, lastSeen: lastSeen)
        case .sendNow(let prompt): try await sendNow(prompt)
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

    private func rewind(before id: String, lastSeen: String?) async throws {
        guard !rewinding, !busy, requests.isEmpty, queued.isEmpty else { throw RuntimeError("Claude Code is busy.") }
        guard let entry = feed.transcript.entries.first(where: { $0.id == id }), case .userPrompt = entry.content else {
            throw RuntimeError("The selected prompt is no longer available.")
        }
        rewinding = true
        defer { rewinding = false }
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
        emit(.history(messages(in: feed.transcript)))
    }

    private func sendNow(_ prompt: PromptSubmission?) async throws {
        guard !rewinding else { throw RuntimeError("Claude Code is rewinding.") }
        if let prompt, prompt.files.isEmpty, let command = SlashCommand(parsing: prompt.text), Provider.claude.handlesLocally(command) {
            try await submit(prompt)
            return
        }
        let draft = try prompt.map(ClaudePrompt.init)
        guard !queued.isEmpty || draft != nil else { return }
        let running = busy
        // Older CLIs interpret send_now as an ordinary interrupt, which can stop background tasks.
        guard !running || supportsSendNow else { throw RuntimeError("This version of Claude Code doesn't support Send Now.") }
        while let next = queued.first {
            try begin(next)
            queued.removeFirst()
        }
        if let draft { try begin(draft) }
        if running {
            do { _ = try await control(["subtype": "interrupt", "send_now": true]) }
            catch {
                // The prompts are already in Claude's input stream. Restoring the draft would duplicate them.
                let message = "Prompts sent, but couldn't speed up delivery: \(error.localizedDescription)"
                feed.record(.notice(.init(kind: .warning, text: message)), emit: emit)
            }
        }
    }

    private func resolveSubagent(_ id: String) throws -> (Subagent, String?) {
        guard let current = SubagentTracker.subagents(in: feed.transcript).first(where: { $0.id == id }) else {
            throw RuntimeError("Unknown Claude subagent.")
        }
        let session = ClaudeSessionID(rawValue: sessionID)
        let source = FileSubagentActivitySource(transcripts: transcripts, projectsDirectory: transcripts.projectsDirectory)
        let taskID = current.agentID ?? source.agentID(session: session, toolUseID: current.id)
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
        emit(.details(details.snapshot()))
    }

    func interrupt() async throws {
        _ = try await control(["subtype": "interrupt"])
    }

    private func control(_ request: JSONValue) async throws -> JSONValue {
        let id = UUID().uuidString
        let (stream, sink) = AsyncThrowingStream<JSONValue, Error>.makeStream()
        controls[id] = sink
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            sink.finish(throwing: RuntimeError("Claude Code did not acknowledge the request."))
        }
        defer {
            deadline.cancel()
            controls[id] = nil
        }
        try write(["type": "control_request", "request_id": .string(id), "request": request])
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
        guard var request = requests[id] else { throw RuntimeError("This Claude Code request has expired.") }
        if let result = try request.answer(choice) {
            try write(result)
            resolve(id)
        } else {
            requests[id] = nil
            emit(.resolved(id))
            request.hook.id = UUID().uuidString
            present(request)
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

    private func present(_ request: ClaudePermission) {
        let id = request.hook.id
        requests[id] = request
        publishRequests()
        emit(.request(id: id, prompt: request.prompt, choices: request.choices))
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
                if id == usageID {
                    supportsUsage = false
                    usageID = nil
                }
                controls[id]?.finish(throwing: RuntimeError(reason))
            } else if initial {
                details.initialize(reply)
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
            if let permission = ClaudePermission(id: id, request: request, session: sessionID) {
                present(permission)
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
                // Claude reports a failed result even after emitting the user interruption marker.
                if case let .notice(notice) = lastEntry, notice.kind == .interrupted, reason == nil {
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
            if queued.isEmpty {
                emit(.status(.done))
                refreshUsage()
            } else { try begin(queued.removeFirst()) }
        case "system":
            if object["subtype"] == "init" {
                supportsSendNow = object["capabilities"]?.arrayValue?.contains("interrupt_send_now_v1") == true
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
