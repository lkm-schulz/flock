import AgentKit
import Foundation
import HerdrKit
import Synchronization
import UniformTypeIdentifiers

actor AntigravityRuntime: AgentRuntime {
    private struct Permission {
        let rpcID: JSONValue
        let options: [String: String]
        let card: AgentRequest
        var form: ElicitationForm?
    }

    private struct PreparedPrompt {
        let submission: PromptSubmission
        let blocks: [JSONValue]
        let user: UserPrompt
    }

    private let executable: String?
    private var process: Process?
    private var input: FileHandle?
    private var emit: @Sendable (AgentEvent) -> Void = { _ in }
    private var session: String?
    private var forkSettings: ForkSettings?
    private var agentRole: String?
    private var additionalDirectories: [String] = []
    private var loading = false
    private var earlyUpdates: [JSONValue] = []
    private var replay: [(role: String, text: String)] = []
    private var streaming = false
    private var sequence = 0
    private var calls: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var prompts: Set<Int> = []
    private var queued: [PreparedPrompt] = [] {
        didSet {
            guard !oldValue.isEmpty || !queued.isEmpty else { return }
            emit(.conversation(.queuedPrompts(queued.map { $0.submission.queueEntry })))
        }
    }
    private var permissions: [String: Permission] = [:]
    private var details = AntigravityStatus()
    private var supportsImages = false
    private var supportsAudio = false
    private var transcript = AntigravityTranscript()
    private var started: Date?

    init() { executable = nil }
    init(executable: String) { self.executable = executable }

    func configureRole(_ name: String) async throws { agentRole = name }

    func configureFolders(_ directories: [String], newWorktree: Bool) async throws {
        guard !newWorktree else { throw AgentError.unsupported("Creating worktrees") }
        additionalDirectories = directories
    }

    func prepareFork(_ settings: ForkSettings) async { forkSettings = settings }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await launch(directory: directory, resume: resume, forkFrom: nil, emit: emit)
    }

    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession {
        guard fork.beforePrompt == nil else { throw AgentError.unsupported("Fork from a message in Antigravity") }
        try await launch(directory: directory, resume: nil, forkFrom: fork.sessionID, emit: emit)
        guard let session else { throw RuntimeError("Antigravity: missing fork session ID") }
        return ForkedSession(id: session, hasHistory: true)
    }

    private func applyForkSettings(in session: String) async throws {
        let preferences: [(AgentSettingID, String?)] = [(.model, forkSettings?.model), (.effort, forkSettings?.effort)]
        for (key, value) in preferences {
            guard let value, let setting = details.status.settings.first(where: { $0.id == key }),
                  setting.current != value, setting.options.contains(where: { $0.id == value && $0.isSelectable }) else { continue }
            try await set(key, value: value, session: session)
        }
    }

    private func launch(directory: String, resume: String?, forkFrom: String?,
                        emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        guard process == nil else { throw RuntimeError("Antigravity is already running.") }
        let child = Process()
        child.executableURL = URL(filePath: try executable ?? runtimeExecutable("agy"))
        var arguments = ["acp"]
        if let agentRole {
            let roles = try await SessionRole.antigravity(directory: directory, executable: child.executableURL?.path)
            guard roles.contains(where: { $0.name == agentRole }) else {
                throw RuntimeError("Antigravity agent unavailable: \(agentRole)")
            }
            arguments += ["--agent", agentRole]
        }
        child.arguments = arguments + additionalDirectories.flatMap { ["--add-dir", $0] }
        // CLI hooks can otherwise forward permission requests to the legacy app.
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("HERDR_") }
        environment["HERDR_VIEW_DIR"] = FlockPaths.directory.appending(path: "antigravity-hooks").path
        environment["PWD"] = directory
        child.environment = environment
        child.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory)
        let stdin = Pipe()
        let stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        let stderr = Pipe()
        child.standardError = stderr
        // A session can exit between checking the process and writing a reply.
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try Task.checkCancellation()
        try child.run()
        let diagnostic = Mutex((tail: Data(), closed: false))
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                diagnostic.withLock { $0.closed = true }
                handle.readabilityHandler = nil
            } else {
                diagnostic.withLock { $0.tail = ($0.tail + data).suffix(2048) }
            }
        }
        process = child
        self.emit = emit
        input = stdin.fileHandleForWriting
        session = resume
        details = AntigravityStatus()
        details.status.currentDirectory = directory
        details.status.projectDirectory = directory
        transcript = AntigravityTranscript()
        loading = true
        Task.detached { [weak self] in
            do {
                for try await line in stdout.fileHandleForReading.bytes.lines {
                    let message = try JSONValue.parse(Data(line.utf8))
                    try await self?.receive(message, from: child)
                }
                // Wait briefly for the exit and stderr after stdout closes. A descendant may keep stderr open.
                for _ in 0..<10 {
                    if !child.isRunning, diagnostic.withLock({ $0.closed }) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                var reason = "Antigravity closed the connection."
                if !child.isRunning {
                    let status = child.terminationReason == .exit ? "exit" : "signal"
                    reason = "Antigravity: \(status) \(child.terminationStatus)"
                }
                let tail = diagnostic.withLock { String(decoding: $0.tail, as: UTF8.self) }
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                await self?.disconnected(child, .failure(tail.isEmpty ? reason : reason + ": " + tail))
            } catch is SignedOutError {
                await self?.disconnected(child, .signedOut)
            } catch {
                await self?.disconnected(child, .failure("Antigravity: \(error.localizedDescription)"))
            }
        }
        do {
            let handshake = try await call("initialize", [
                "protocolVersion": 1, "clientCapabilities": ["elicitation": ["form": [:]]], "clientInfo": ["name": "flock", "version": "1"],
            ])
            guard handshake["protocolVersion"]?.intValue == 1 else {
                throw RuntimeError("Antigravity: unsupported ACP version")
            }
            let capabilities = handshake["agentCapabilities"]?["promptCapabilities"]
            supportsImages = capabilities?["image"]?.boolValue == true
            supportsAudio = capabilities?["audio"]?.boolValue == true
            details.status.version = handshake["agentInfo"]?["version"]?.stringValue
            var params: [String: JSONValue] = ["cwd": .string(directory), "mcpServers": []]
            if let forkFrom {
                let capabilities = handshake["agentCapabilities"]
                guard capabilities?["sessionCapabilities"]?["fork"]?.objectValue != nil,
                      capabilities?["loadSession"]?.boolValue == true else {
                    throw AgentError.unsupported("Fork in Antigravity")
                }
                params["sessionId"] = .string(forkFrom)
                let fork = try await call("session/fork", .object(params))
                guard child === process, let id = fork["sessionId"]?.stringValue, !id.isEmpty, id != forkFrom else {
                    throw RuntimeError("Antigravity: invalid fork session ID")
                }
                // Antigravity activates the fork without replaying history. Load the child on a fresh connection.
                stop()
                try await start(directory: directory, resume: id, emit: emit)
                return
            }
            if let resume {
                guard handshake["agentCapabilities"]?["loadSession"]?.boolValue == true else {
                    throw RuntimeError("Antigravity: loading saved sessions is unsupported")
                }
                params["sessionId"] = .string(resume)
            }
            let result = try await call(resume == nil ? "session/new" : "session/load", .object(params))
            guard child === process, let id = result["sessionId"]?.stringValue ?? resume,
                  !id.isEmpty, resume == nil || resume == id else {
                throw RuntimeError("Antigravity: invalid session ID")
            }
            session = id
            for params in earlyUpdates where params["sessionId"]?.stringValue == id {
                if let update = params["update"] { handle(update) }
            }
            earlyUpdates.removeAll()
            details.status.sessionID = id
            details.configure(result)
            details.usage(result)
            // Before the first status, so the settings of the source don't look like changes in the fork.
            if forkSettings != nil {
                try await applyForkSettings(in: id)
                guard child === process else { throw CancellationError() }
            }
            emit(.identity(id))
            publishStatus()
            transcript.finishReplay(emit: emit)
            if !replay.isEmpty { emit(.history(replay)) }
            replay.removeAll()
            loading = false
            streaming = false
            emit(.status(permissions.isEmpty ? .idle : .blocked))
        } catch {
            if child === process { stop() }
            throw error
        }
    }

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        guard let session, !loading else { throw RuntimeError("Antigravity is unavailable.") }
        switch action {
        case .sendNow(let prompt):
            if let prompt, let command = localCommand(prompt) {
                try await configure(command, in: session)
                break
            }
            let draft = try prompt.map(prepare)
            while let next = queued.first {
                try begin(next, in: session)
                queued.removeFirst()
            }
            if let draft { try begin(draft, in: session) }
        case .recallQueued(let clientID):
            guard let index = queued.firstIndex(where: { $0.submission.clientID == clientID }) else {
                throw RuntimeError("The Antigravity prompt is no longer queued.")
            }
            queued.remove(at: index)
        case .discard(let prompts):
            guard queued.allSatisfy({ $0.submission.files.isEmpty }),
                  queued.map({ $0.submission.text }).joined(separator: "\n") == prompts.joined(separator: "\n") else {
                throw RuntimeError("The Antigravity prompt queue changed.")
            }
            queued.removeAll()
        case .commands: return FlockUpdate(commands: details.offeredCommands)
        case let .setting(id, value):
            try await set(id, value: value, session: session)
            publishStatus()
        case .cycleMode:
            let mode = try details.setting(.mode)
            guard !mode.options.isEmpty else { throw AgentError.unsupported("Mode cycling") }
            let index = mode.options.firstIndex { $0.id == mode.current } ?? -1
            let next = mode.options[(index + 1) % mode.options.count].id
            try await set(.mode, value: next, session: session)
            publishStatus()
            return FlockUpdate(mode: try details.setting(.mode).current)
        case let .respond(id, response):
            try respond(id: id, response: response)
            return FlockUpdate(outcome: .accepted)
        default: throw AgentError.unsupported("Antigravity action")
        }
        return FlockUpdate()
    }

    func submit(_ prompt: PromptSubmission) async throws {
        guard let session, !loading else { throw RuntimeError("Antigravity is unavailable.") }
        if let command = localCommand(prompt) {
            try await configure(command, in: session)
            return
        }
        let prepared = try prepare(prompt)
        if prompt.delivery == .queue, !prompts.isEmpty { queued.append(prepared) }
        else { try begin(prepared, in: session) }
    }

    private func localCommand(_ prompt: PromptSubmission) -> SlashCommand? {
        guard prompt.files.isEmpty, let command = SlashCommand(parsing: prompt.text),
              Provider.antigravity.handlesLocally(command) else { return nil }
        return command
    }

    private func prepare(_ prompt: PromptSubmission) throws -> PreparedPrompt {
        var blocks: [JSONValue] = []
        var paths: [String] = []
        var images: [String] = []
        var audio: [UserPrompt.AudioAttachment] = []
        for file in prompt.files {
            guard file.isFileURL else { throw AgentError.invalidResponse("Choose a local file.") }
            guard let type = UTType(filenameExtension: file.pathExtension), let mime = type.preferredMIMEType,
                  (type.conforms(to: .image) && supportsImages) || (type.conforms(to: .audio) && supportsAudio)
            else {
                paths.append(file.path)
                continue
            }
            let image = type.conforms(to: .image)
            let data = try Data(contentsOf: file)
            blocks.append(["type": image ? "image" : "audio", "mimeType": .string(mime), "data": .string(data.base64EncodedString())])
            if image { images.append(file.path) }
            else { audio.append(.init(path: file.path, index: images.count + audio.count)) }
        }
        let text = (paths + [prompt.text]).filter { !$0.isEmpty }.joined(separator: "\n")
        if !text.isEmpty { blocks.insert(["type": "text", "text": .string(text)], at: 0) }
        var user = UserPrompt(parts: [.typed(text)], imagePaths: images, clientID: prompt.clientID)
        if !audio.isEmpty { user.audio = audio }
        return PreparedPrompt(submission: prompt, blocks: blocks, user: user)
    }

    private func begin(_ prompt: PreparedPrompt, in session: String) throws {
        sequence += 1
        try write([
            "id": .int(sequence), "method": "session/prompt",
            "params": ["sessionId": .string(session), "prompt": .array(prompt.blocks)],
        ])
        if prompts.isEmpty { started = Date() }
        prompts.insert(sequence)
        streaming = false
        details.status.idleSince = nil
        publishStatus()
        transcript.prompt(prompt.user, emit: emit)
        emit(.message(role: "user", text: prompt.user.text))
        emit(.status(permissions.isEmpty ? .working : .blocked))
    }

    func interrupt() throws {
        guard let session else { throw RuntimeError("Antigravity is unavailable.") }
        try write(["method": "session/cancel", "params": ["sessionId": .string(session)]])
        for (id, request) in permissions {
            if request.form != nil { try write(["id": request.rpcID, "result": ["action": "cancel"]]) }
            else { try respond(to: request.rpcID, outcome: ["outcome": "cancelled"]) }
            resolve(id)
        }
    }

    func answer(id: String, choice: String) throws {
        guard let request = permissions[id], let value = request.options[choice] else {
            throw RuntimeError("Antigravity: unknown permission option")
        }
        try respond(id: id, response: .choose(optionID: value))
    }

    private func respond(id: String, response: RequestResponse) throws {
        guard let request = permissions[id] else { throw AgentError.requestGone(id: id) }
        switch response {
        case .choose(let value) where request.options.values.contains(value):
            try respond(to: request.rpcID, outcome: ["outcome": "selected", "optionId": .string(value)])
        case .answer(let answers):
            guard let form = request.form else { throw AgentError.invalidResponse("Choose an offered response.") }
            try write(["id": request.rpcID, "result": try form.response(answers)])
        case .deny where request.form != nil:
            try write(["id": request.rpcID, "result": ["action": "decline"]])
        default: throw AgentError.invalidResponse("Choose an offered response.")
        }
        resolve(id)
        if permissions.isEmpty { emit(.status(prompts.isEmpty ? .idle : .working)) }
    }

    func close() async {
        let child = process
        stop()
        await child?.waitForAgentExit()
    }

    func stop() {
        try? input?.close()
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        session = nil
        for call in calls.values { call.resume(throwing: CancellationError()) }
        calls.removeAll()
        for id in permissions.keys { resolve(id) }
        prompts.removeAll()
        queued.removeAll()
        earlyUpdates.removeAll()
        transcript = AntigravityTranscript()
        replay.removeAll()
        emit = { _ in }
    }

    private func disconnected(_ child: Process, _ event: AgentEvent) {
        guard process === child else { return }
        let error: any Error = if case .failure(let reason) = event { RuntimeError(reason) } else { SignedOutError() }
        for call in calls.values { call.resume(throwing: error) }
        calls.removeAll()
        let report = emit
        stop()
        if !loading { report(event) }
    }

    private func write(_ fields: [String: JSONValue]) throws {
        guard let input else { throw RuntimeError("Antigravity is disconnected.") }
        var request = fields
        request["jsonrpc"] = "2.0"
        var data = try JSONValue.object(request).data()
        data.append(10)
        try input.write(contentsOf: data)
    }

    private func call(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        try Task.checkCancellation()
        sequence += 1
        let id = sequence
        try write(["id": .int(id), "method": .string(method), "params": params])
        let deadline = Task {
            try await Task.sleep(for: .seconds(45))
            calls.removeValue(forKey: id)?.resume(throwing: RuntimeError("Antigravity: \(method) timed out"))
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { calls[id] = $0 }
        } onCancel: {
            Task { await self.cancelCall(id) }
        }
    }

    private func cancelCall(_ id: Int) {
        calls.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func receive(_ message: JSONValue, from child: Process) throws {
        guard child === process else { return }
        if let method = message["method"]?.stringValue {
            let params = message["params"] ?? [:]
            if let id = message["id"] {
                if method == "session/request_permission", let session, params["sessionId"]?.stringValue == session {
                    try permission(id, params, session: session)
                } else if method == "elicitation/create", let session, params["sessionId"]?.stringValue == session {
                    try elicit(id, params, session: session)
                } else {
                    try write(["id": id, "error": ["code": -32601, "message": "Method not found"]])
                }
            } else if method == "session/update", loading, session == nil {
                // The agent can announce available commands before session/new returns the session ID.
                earlyUpdates.append(params)
            } else if method == "session/update", params["sessionId"]?.stringValue == session,
                      let update = params["update"] {
                handle(update)
            }
            return
        }
        guard let id = message["id"]?.intValue else { return }
        let error = message["error"].map { rpcError($0) }
        if let call = calls.removeValue(forKey: id) {
            if let error { call.resume(throwing: error) }
            else if let result = message["result"] { call.resume(returning: result) }
            else { call.resume(throwing: RuntimeError("Antigravity: invalid response")) }
        } else if prompts.remove(id) != nil {
            if prompts.isEmpty {
                for pending in permissions.keys { resolve(pending) }
                streaming = false
            }
            if let error { throw error }
            guard let result = message["result"], let reason = result["stopReason"]?.stringValue, !reason.isEmpty else {
                throw RuntimeError("Invalid session/prompt response")
            }
            if prompts.isEmpty {
                details.usage(result)
                let elapsed = started.map { Int(Date().timeIntervalSince($0) * 1000) }
                details.status.durationMilliseconds = (details.status.durationMilliseconds ?? 0) + (elapsed ?? 0)
                details.status.idleSince = Date()
                publishStatus()
                transcript.finishTurn(interrupted: reason == "cancelled", duration: elapsed, emit: emit)
                if reason != "end_turn", reason != "cancelled" {
                    notice("Antigravity stopped: \(reason)")
                }
                if let session, let next = queued.first {
                    try begin(next, in: session)
                    queued.removeFirst()
                } else {
                    emit(.status(reason == "cancelled" ? .idle : .done))
                }
            }
        }
    }

    private func rpcError(_ error: JSONValue) -> any Error {
        SignedOutError(error) ?? RuntimeError("Antigravity: \(error["message"]?.stringValue ?? "invalid server response")")
    }

    private func handle(_ update: JSONValue) {
        transcript.consume(update, loading: loading, emit: emit)
        switch update["sessionUpdate"]?.stringValue {
        case "agent_message_chunk", "user_message_chunk":
            guard let text = update["content"]?["text"]?.stringValue, !text.isEmpty else { return }
            let role = update["sessionUpdate"]?.stringValue == "user_message_chunk" ? "user" : "assistant"
            if loading {
                if replay.last?.role == role { replay[replay.count - 1].text += text }
                else { replay.append((role, text)) }
            } else if role == "assistant" {
                if streaming { emit(.delta(text)) }
                else { emit(.message(role: role, text: text)) }
                streaming = true
            }
        case "tool_call":
            guard let title = update["title"]?.stringValue else { return }
            streaming = false
            if loading { replay.append(("tool", title)) }
            else { emit(.message(role: "tool", text: title)) }
        case "config_option_update":
            details.configure(update)
            publishStatus()
        case "current_mode_update":
            if let mode = update["currentModeId"]?.stringValue, let index = details.status.settings.firstIndex(where: { $0.id == .mode }) {
                details.status.settings[index].current = mode
                publishStatus()
            }
        case "usage_update":
            details.usage(update)
            publishStatus()
        case "available_commands_update":
            details.updateCommands(update)
        case "session_info_update":
            details.usage(update)
            publishStatus()
            if let title = update["title"]?.stringValue { emit(.conversation(.title(title))) }
        default: break
        }
    }

    private func permission(_ rpcID: JSONValue, _ params: JSONValue, session: String) throws {
        let tool = params["toolCall"]
        var prompt = tool?["title"]?.stringValue ?? "Allow this action?"
        if let input = tool?["rawInput"], let details = String(data: try input.data(), encoding: .utf8) {
            prompt += "\n" + details
        }
        var choices: [String] = []
        var offered: [ApprovalOption] = []
        var options: [String: String] = [:]
        for option in params["options"]?.arrayValue ?? [] {
            guard let value = option["optionId"]?.stringValue, !options.values.contains(value) else { continue }
            var label = option["name"]?.stringValue ?? value
            while options[label] != nil { label += " (\(value))" }
            let role: ApprovalOption.Role = switch option["kind"]?.stringValue {
            case "allow_once": .allowOnce
            case "allow_always": .allowAlways
            case "reject_once": .deny
            default: .cancel
            }
            offered.append(.init(id: value, label: label, role: role))
            choices.append(label)
            options[label] = value
        }
        guard !choices.isEmpty else {
            try respond(to: rpcID, outcome: ["outcome": "cancelled"])
            return
        }
        let id = UUID().uuidString
        let mapped = transcript.tool(tool ?? [:])
        var card = AgentRequest(
            id: id, session: .init(kind: .antigravity, value: session), created: Date(),
            kind: .approval(AntigravityTool.approval(mapped, options: offered)), itemID: tool?["toolCallId"]?.stringValue
        )
        card.requiresExplicitAnswer = true
        permissions[id] = Permission(rpcID: rpcID, options: options, card: card)
        publishCards()
        emit(.request(id: id, prompt: prompt, choices: choices))
        emit(.status(.blocked))
    }

    private func respond(to id: JSONValue, outcome: JSONValue) throws {
        try write(["id": id, "result": ["outcome": outcome]])
    }

    private func resolve(_ id: String) {
        permissions.removeValue(forKey: id)
        emit(.resolved(id))
        publishCards()
    }

    private func elicit(_ rpcID: JSONValue, _ params: JSONValue, session: String) throws {
        guard let form = ElicitationForm(params) else {
            try write(["id": rpcID, "result": ["action": "cancel"]])
            notice("Antigravity requested an unsupported form.")
            return
        }
        let id = UUID().uuidString
        let card = AgentRequest(
            id: id, session: .init(kind: .antigravity, value: session), created: Date(),
            kind: .questions(form.questions), itemID: params["toolCallId"]?.stringValue
        )
        permissions[id] = Permission(rpcID: rpcID, options: [:], card: card, form: form)
        publishCards()
        emit(.status(.blocked))
    }

    private func publishCards() {
        emit(.cards(permissions.values.map(\.card).sorted { $0.created < $1.created }))
    }

    private func publishStatus() {
        details.status.capturedAt = Date()
        emit(.details(details.status))
    }

    private func notice(_ text: String) {
        emit(.message(role: "system", text: text))
        emit(.conversation(.upsert([.init(id: UUID().uuidString, content: .notice(.init(kind: .info, text: text)))])))
    }

    private func configure(_ command: SlashCommand, in session: String) async throws {
        let id = AgentSettingID(rawValue: command.name)
        let setting = try details.setting(id)
        let available = setting.options.map(\.label).joined(separator: ", ")
        if command.arguments.isEmpty {
            notice("/\(command.name): \(setting.displayValue ?? "unknown")\nAvailable: \(available)")
            return
        }
        guard let selected = setting.options.first(where: {
            $0.id.lowercased() == command.arguments.lowercased() || $0.label.lowercased() == command.arguments.lowercased()
        }) else {
            throw RuntimeError("Antigravity: choose a value for /\(command.name) from \(available)")
        }
        try await set(id, value: selected.id, session: session)
        let result = try details.setting(id)
        if id == .effort, result.current == selected.id {
            // The transcript shows the change below the command (`SettingChange`).
            emit(.conversation(.upsert([.init(id: UUID().uuidString, timestamp: Date(), content: .slashCommand(command))])))
        } else {
            notice("/\(command.name): \(result.displayValue ?? selected.label)")
        }
        publishStatus()
    }

    /// Changes a setting; the caller publishes the new status.
    private func set(_ id: AgentSettingID, value: String, session: String) async throws {
        let key = try details.configID(id, value: value)
        let result = try await call("session/set_config_option", [
            "sessionId": .string(session), "configId": .string(key), "value": .string(value),
        ])
        if result["configOptions"]?.arrayValue != nil {
            details.configure(result)
        } else if let index = details.status.settings.firstIndex(where: { $0.id == id }) {
            details.status.settings[index].current = value
        }
    }
}
