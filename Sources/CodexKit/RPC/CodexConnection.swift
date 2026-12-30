import AgentKit
import Foundation
import HerdrKit
import Synchronization

/// Error reply of the app-server to a client request.
struct CodexServerError: LocalizedError, Sendable, Hashable, CustomStringConvertible {
    var code: Int
    var message: String

    var description: String { message }
    var errorDescription: String? { message }

    /// `thread/resume` of a thread before its first turn is recorded: the daemon has no rollout file yet
    /// ("no rollout found ..."), the file exists but is still empty ("... is empty"), or the daemon started the thread
    /// itself and has recorded nothing ("list_turns is not supported yet").
    var isMissingRollout: Bool {
        message.hasPrefix("no rollout found") || message == "list_turns is not supported yet"
            || (message.contains("failed to read session metadata") && message.hasSuffix(" is empty"))
    }
}

/// Message the app-server sends without being asked.
enum CodexInbound: Sendable {
    case notification(method: String, params: JSONValue)
    /// Server request; answer with `CodexConnection.respond` or `respondError`.
    case request(id: JSONValue, method: String, params: JSONValue)
}

/// JSON-RPC 2.0 over one `CodexChannel`: numbers client requests, matches replies by id and hands every other inbound
/// message to `run`.
///
/// Contract:
/// - `run` reads until the channel finishes and returns the reason; afterwards every pending and later `request`
///   throws `AgentError.unavailable` with that reason.
/// - `request` returns the `result` of the reply; an error reply throws `CodexServerError`. `post` splits the request
///   into writing and waiting; the timeout starts with the wait.
final class CodexConnection: Sendable {
    let id = UUID()
    private struct State {
        var nextID = 0
        var pending: [Int: Reply] = [:]
        var closedReason: String?
    }

    private let channel: any CodexChannel
    private let state = Mutex(State())
    private let log: @Sendable (String) -> Void

    init(channel: any CodexChannel, log: @escaping @Sendable (String) -> Void) {
        self.channel = channel
        self.log = log
    }

    func run(_ handle: @Sendable (CodexInbound) -> Void) async -> String {
        var reason = "the Codex app-server closed the connection"
        do {
            for try await data in channel.messages() {
                receive(data, handle)
            }
        } catch {
            reason = (error as? AgentError).flatMap { if case let .unavailable(text) = $0 { text } else { nil } }
                ?? error.localizedDescription
        }
        close(reason)
        return reason
    }

    func close(_ reason: String) {
        let pending = state.withLock { state -> [Reply] in
            if state.closedReason == nil { state.closedReason = reason }
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for reply in pending { reply.resolve(.failure(AgentError.unavailable(reason))) }
        channel.close()
    }

    func request(_ method: String, _ params: JSONValue = .object([:]), timeout: Duration? = nil) async throws -> JSONValue {
        try await post(method, params, timeout: timeout)()
    }

    /// Returns once the request is written, also while the app-server is suspended. The result waits for the reply.
    func post(
        _ method: String, _ params: JSONValue, timeout: Duration? = nil
    ) async throws -> @Sendable () async throws -> JSONValue {
        let reply = Reply()
        let id = try state.withLock { state -> Int in
            if let reason = state.closedReason { throw AgentError.unavailable(reason) }
            defer { state.nextID += 1 }
            state.pending[state.nextID] = reply
            return state.nextID
        }
        let message: JSONValue = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params]
        do {
            try await channel.send(message.data())
        } catch {
            state.withLock { _ = $0.pending.removeValue(forKey: id) }
            throw error
        }
        return { [self] in
            let timer = timeout.map { limit in
                Task {
                    try await Task.sleep(for: limit)
                    let pending = state.withLock { $0.pending.removeValue(forKey: id) }
                    pending?.resolve(.failure(AgentError.unavailable("Codex: \(method) timed out")))
                }
            }
            defer { timer?.cancel() }
            return try await reply.value()
        }
    }

    /// `CodexChannel.flush`.
    func flush() async throws { try await channel.flush() }

    func notify(_ method: String, _ params: JSONValue? = nil) async throws {
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { message["params"] = params }
        try await channel.send(JSONValue.object(message).data())
    }

    func respond(to id: JSONValue, result: JSONValue) async throws {
        try await channel.send(JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).data())
    }

    func respondError(to id: JSONValue, code: Int, message: String) async throws {
        let error: JSONValue = ["code": .int(code), "message": .string(message)]
        try await channel.send(JSONValue.object(["jsonrpc": "2.0", "id": id, "error": error]).data())
    }

    private func receive(_ data: Data, _ handle: (CodexInbound) -> Void) {
        guard let message = try? JSONValue.parse(data), case let .object(fields) = message else {
            log("codex: dropped a message that is not a JSON object (\(data.count) bytes)")
            return
        }
        if let method = fields["method"]?.stringValue {
            let params = fields["params"] ?? .object([:])
            if let id = fields["id"] {
                handle(.request(id: id, method: method, params: params))
            } else {
                handle(.notification(method: method, params: params))
            }
            return
        }
        guard let id = fields["id"]?.intValue else {
            log("codex: dropped a reply without a numeric id")
            return
        }
        guard let reply = state.withLock({ $0.pending.removeValue(forKey: id) }) else {
            log("codex: dropped a reply to unknown request \(id)")
            return
        }
        if let error = fields["error"] {
            reply.resolve(.failure(CodexServerError(
                code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue ?? "unknown error"
            )))
        } else {
            reply.resolve(.success(fields["result"] ?? .null))
        }
    }
}

/// One-shot reply slot: `resolve` may run before or after `value()` starts waiting.
private final class Reply: Sendable {
    private struct State {
        var result: Result<JSONValue, Error>?
        var waiter: CheckedContinuation<JSONValue, Error>?
    }

    private let state = Mutex(State())

    func resolve(_ result: Result<JSONValue, Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<JSONValue, Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(with: result)
    }

    func value() async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state -> Result<JSONValue, Error>? in
                if state.result == nil { state.waiter = continuation }
                return state.result
            }
            if let result { continuation.resume(with: result) }
        }
    }
}
