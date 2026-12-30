import AgentKit
import Foundation

struct ForkSettings: Codable, Sendable {
    let model: String?
    let effort: String?

    init(_ settings: [AgentSetting]) {
        model = settings.first { $0.id == .model }?.current
        effort = settings.first { $0.id == .effort }?.current
    }
}

struct SessionFork: Sendable {
    let sessionID: String
    let beforePrompt: String?
}

struct ForkedSession: Sendable {
    let id: String
    let hasHistory: Bool
}

protocol AgentRuntime: Sendable {
    var pendingRewind: String? { get async }
    func configureRole(_ name: String) async throws
    func configureFolders(_ directories: [String], newWorktree: Bool) async throws
    func prepareFork(_ settings: ForkSettings) async
    init()
    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession
    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws
    func startEmpty(directory: String, previousID: String, emit: @escaping @Sendable (AgentEvent) -> Void) async throws
    /// Return false only when the provider has no rename operation.
    func renameSession(to name: String) async throws -> Bool
    func submit(_ prompt: PromptSubmission) async throws
    func perform(_ action: AgentAction) async throws -> FlockUpdate
    func compactWhileIdle(by deadline: ContinuousClock.Instant) async throws -> Bool
    func interrupt() async throws
    func answer(id: String, choice: String) async throws
    func stop() async
    /// Makes a process shared by several sessions drop this one, so that the next start reads the configuration files.
    /// The session keeps its settings. Nothing to do for an agent with a process per session.
    func unload() async throws
    /// Processes to suspend while the Mac sleeps. Throws the reason why the agent can't be suspended.
    var agentProcesses: AgentProcesses { get async throws }
    /// Requests the end of the running turn and of its subagents. Returns once the request is written, also while the
    /// agent is suspended; the result waits for the reply and throws when a part keeps running. Queued messages stay
    /// queued until the next message. A suspended agent that still has earlier input to read can keep the request from
    /// being written; a cancelled call then writes nothing.
    func postInterrupt() async throws -> @Sendable () async throws -> Void
    /// Check for work the agent may have accepted since the last client event.
    func validateHandoff() async throws
    func refreshStatus() async throws
    /// Stops the runtime and returns once the session can be opened by another runtime.
    func close() async
}

extension AgentRuntime {
    var pendingRewind: String? { nil }
    func configureRole(_ name: String) async throws { throw AgentError.unsupported("Agent role") }
    func configureFolders(_ directories: [String], newWorktree: Bool) async throws {
        throw AgentError.unsupported("Session folders")
    }
    func prepareFork(_ settings: ForkSettings) async {}
    func unload() async throws {}
    var agentProcesses: AgentProcesses { get throws { throw RuntimeError("The agent doesn’t support pausing") } }
    func postInterrupt() async throws -> @Sendable () async throws -> Void {
        try await interrupt()
        return {}
    }
    func validateHandoff() async throws {}
    func refreshStatus() async throws { throw AgentError.unsupported("Refresh Session Status") }
    func close() async { await stop() }

    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession {
        throw AgentError.unsupported("Fork")
    }

    func compactWhileIdle(by deadline: ContinuousClock.Instant) async throws -> Bool {
        guard ContinuousClock.now <= deadline else { return false }
        _ = try await perform(.compact)
        return true
    }

    func renameSession(to name: String) async throws -> Bool { false }

    func send(_ text: String) async throws {
        try await submit(PromptSubmission(text: text))
    }

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        throw AgentError.unsupported("Session action")
    }

    func startEmpty(directory: String, previousID: String, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        try await start(directory: directory, resume: previousID, emit: emit)
    }
}

enum RuntimeActivity: String, Sendable {
    case connecting, idle, working, blocked, done
}

enum AgentEvent: Sendable {
    case outputStarted
    /// A shared process read the configuration files for this session.
    case settingsLoaded
    case identity(String)
    case worktreeDirectory(String)
    case details(SessionStatus)
    case conversation(ConversationUpdate)
    case cards([AgentRequest])
    case history([(role: String, text: String)])
    case status(RuntimeActivity)
    // An idle thread with history may represent a restored conversation or a newly finished turn.
    case idleWithHistory
    case message(role: String, text: String)
    case delta(String)
    case request(id: String, prompt: String, choices: [String], allowsText: Bool = false)
    case resolved(String)
    case failure(String)
    /// The session ended for lack of a sign-in.
    case signedOut
}

struct RuntimeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Result of `work`. Throws `reason` after `limit` and cancels `work`, but doesn't wait for its end.
func within<T: Sendable>(_ limit: Duration, orThrow reason: String,
                         _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let (stream, result) = AsyncThrowingStream<T, Error>.makeStream()
    let request = Task {
        do {
            result.yield(try await work())
            result.finish()
        } catch { result.finish(throwing: error) }
    }
    let deadline = Task {
        try await Task.sleep(for: limit)
        result.finish(throwing: RuntimeError(reason))
    }
    defer {
        request.cancel()
        deadline.cancel()
    }
    for try await value in stream { return value }
    throw CancellationError()
}

package func runtimeExecutable(_ name: String) throws -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    for directory in paths + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
        let path = directory + "/" + name
        if directory.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    throw RuntimeError("\(name): executable not found")
}

extension Process {
    func waitForAgentExit() async {
        // Two processes on one session would interleave writes to the transcript.
        let deadline = ContinuousClock.now + .seconds(5)
        while self.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        guard self.isRunning else { return }
        kill(self.processIdentifier, SIGKILL)
        while self.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
