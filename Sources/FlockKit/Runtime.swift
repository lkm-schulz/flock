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
    func compactWhileIdle() async throws -> Bool
    func interrupt() async throws
    func answer(id: String, choice: String) async throws
    func stop() async
}

extension AgentRuntime {
    var pendingRewind: String? { nil }
    func prepareFork(_ settings: ForkSettings) async {}

    @discardableResult
    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) async throws -> ForkedSession {
        throw AgentError.unsupported("Fork")
    }

    func compactWhileIdle() async throws -> Bool {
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
    case identity(String)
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
}

struct RuntimeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
