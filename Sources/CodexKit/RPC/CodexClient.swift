import AgentKit
import Foundation
import HerdrKit
import Synchronization

/// Shared connection to the Codex app-server of one `CODEX_HOME`: connects, performs the handshake, reconnects with
/// backoff, and fans inbound messages out to every subscriber.
///
/// Contract:
/// - Isolation: `Sendable`; call from any context.
/// - `start()` launches the supervisor once; later calls do nothing. `stop()` ends it and closes the connection.
/// - `events()` returns a new stream per call. It yields `.connected` first when a connection is up, then every event
///   in arrival order, and finishes when the client stops.
/// - `request` waits for a connection attempt in progress, and throws `AgentError.unavailable` with the reason of the
///   last failure while the client waits to reconnect.
/// - `server` tells a connected server from one that is absent (`CodexServerAbsent`) and from one that failed
///   otherwise. While absent, attempts repeat at the initial backoff, so a daemon start shows within that interval;
///   other failures back off up to the maximum. After each absent attempt `orphanedDaemon` runs: a pid it returns makes
///   the server `.orphaned` instead of `.absent` (a daemon process that runs without a socket).
/// - Server requests outside `handledRequests` are answered with JSON-RPC error -32601, handled requests without a
///   `threadId` with -32602; both are logged.
/// - `serverVersion` is the Codex version from the `initialize` reply of the current or last connection;
///   `versionMismatch` describes a server outside `compatibility`: older than `protocolVersion`, of another major
///   version, or without a readable version. A newer server of the same major version is compatible, since the
///   app-server only adds optional fields and methods between such releases (checked up to `checkedVersion`).
public final class CodexClient: Sendable {
    public enum Event: Sendable {
        case connected
        /// The connection dropped or an attempt failed; the value is the reason.
        case disconnected(String)
        case notification(method: String, params: JSONValue)
        /// A server request; answer it with `respond(to:result:)`.
        case request(id: JSONValue, method: String, params: JSONValue, connectionID: UUID)
    }

    /// Server requests the sessions answer.
    static let handledRequests: Set<String> = [
        "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval",
        "item/tool/requestUserInput", MCPElicitation.method,
    ]

    /// What the last connection attempt found.
    public enum Server: Sendable, Hashable {
        /// No attempt ended yet.
        case unknown
        case connected
        /// No app-server listens (`CodexServerAbsent`).
        case absent
        /// No app-server listens, but the daemon process `pid` of the `CODEX_HOME` still runs: it lost its socket.
        case orphaned(pid: Int32)
        /// A server may be there, but the connection or handshake failed.
        case unreachable
    }

    private struct State {
        var connection: CodexConnection?
        var connecting = false
        var lastFailure: String?
        var absent = false
        /// Daemon pid found running while absent.
        var orphan: Int32?
        var waiters: [UUID: CheckedContinuation<CodexConnection, Error>] = [:]
        var subscribers: [UUID: AsyncStream<Event>.Continuation] = [:]
        var supervisor: Task<Void, Never>?
        var stopped = false
        /// `userAgent` of the last `initialize` reply.
        var userAgent: String?
    }

    /// Oldest compatible server: CodexKit uses app-server fields and methods of this version (`rootTurnId`,
    /// `subAgentActivity`, async questions, `thread/backgroundTerminals/*`) and the TUI of this version (screen text,
    /// slash command catalog).
    public static let protocolVersion = "0.177.4"
    /// Newest Codex version whose schema was compared for every method, notification and field CodexKit uses.
    public static let checkedVersion = "0.177.4"

    /// `CFBundleShortVersionString` of the running app, else `dev` (tests, `swift run`).
    public static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private let transport: any CodexTransport
    private let clientName: String
    private let clientTitle: String
    private let clientVersion: String
    private let initialBackoff: Duration
    private let maxBackoff: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let orphanedDaemon: @Sendable () -> Int32?
    let log: @Sendable (String) -> Void
    private let state = Mutex(State())

    public init(
        transport: any CodexTransport, clientName: String = "herdr_view", clientTitle: String = "Flock",
        clientVersion: String = CodexClient.appVersion, initialBackoff: Duration = .milliseconds(500),
        maxBackoff: Duration = .seconds(10), sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        orphanedDaemon: @escaping @Sendable () -> Int32? = { nil },
        log: @escaping @Sendable (String) -> Void = CodexClient.standardErrorLog
    ) {
        self.transport = transport
        self.clientName = clientName
        self.clientTitle = clientTitle
        self.clientVersion = clientVersion
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.sleep = sleep
        self.orphanedDaemon = orphanedDaemon
        self.log = log
    }

    public static let standardErrorLog: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    deinit { stop() }

    public func start() {
        state.withLock { state in
            guard state.supervisor == nil, !state.stopped else { return }
            state.connecting = true
            state.supervisor = Task.detached { [weak self] in await self?.supervise() }
        }
    }

    public func stop() {
        let (supervisor, connection, waiters, subscribers) = state.withLock { state in
            state.stopped = true
            defer {
                state.waiters = [:]
                state.subscribers = [:]
                state.connection = nil
            }
            return (state.supervisor, state.connection, Array(state.waiters.values), Array(state.subscribers.values))
        }
        supervisor?.cancel()
        connection?.close("client stopped")
        for waiter in waiters { waiter.resume(throwing: AgentError.unavailable("Codex client stopped")) }
        for subscriber in subscribers { subscriber.finish() }
    }

    public var isConnected: Bool { state.withLock { $0.connection != nil } }

    public var server: Server {
        state.withLock { state in
            if state.connection != nil { return .connected }
            if state.lastFailure == nil { return .unknown }
            guard state.absent else { return .unreachable }
            return state.orphan.map { .orphaned(pid: $0) } ?? .absent
        }
    }

    /// Reason of the last failed connection attempt while no connection is up; nil while connected, before the first
    /// attempt ended, and after `stop()`.
    public var failure: String? {
        state.withLock { $0.connection == nil && !$0.stopped ? $0.lastFailure : nil }
    }

    /// True after `stop()`; retry loops end then, since every later request fails.
    var isStopped: Bool { state.withLock { $0.stopped } }

    /// Codex version of the app-server from its user agent; nil before a handshake or when the agent names none.
    public var serverVersion: String? {
        state.withLock { $0.userAgent }.flatMap(Self.version(userAgent:))
    }

    /// Why the app-server may not match the wire types; nil before a handshake and while the server is compatible.
    public var versionMismatch: String? {
        guard let agent = state.withLock({ $0.userAgent }) else { return nil }
        guard let version = Self.version(userAgent: agent) else {
            return "\(clientTitle) cannot read the version of the Codex app-server (\(agent)); it follows Codex \(Self.protocolVersion)."
        }
        switch Self.compatibility(of: version) {
        case .compatible:
            return nil
        case .older:
            return "The Codex app-server runs Codex \(version); \(clientTitle) needs Codex \(Self.protocolVersion) or later, so some controls may fail."
        case .otherMajor:
            return "The Codex app-server runs Codex \(version), a major version \(clientTitle) was not checked against; some events may not show."
        case .unreadable:
            return "\(clientTitle) cannot read the Codex app-server version \(version); it follows Codex \(Self.protocolVersion)."
        }
    }

    enum Compatibility: Equatable {
        case compatible, older, otherMajor, unreadable
    }

    /// How a server of Codex `version` relates to `protocolVersion`; a pre-release suffix (`-alpha.1`) is ignored.
    static func compatibility(of version: String) -> Compatibility {
        func numbers(_ version: String) -> [Int]? {
            let core = version.split(separator: "-", maxSplits: 1).first ?? ""
            let parts = core.split(separator: ".").map { Int($0) }
            guard parts.count == 3, !parts.contains(nil) else { return nil }
            return parts.compactMap(\.self)
        }
        guard let server = numbers(version), let base = numbers(protocolVersion) else { return .unreadable }
        if server[0] != base[0] { return .otherMajor }
        return server.lexicographicallyPrecedes(base) ? .older : .compatible
    }

    /// The version of the first `name/version` token of a user agent (`codex-tui/0.167.0 (Mac OS ...)`).
    static func version(userAgent: String) -> String? {
        guard let token = userAgent.split(separator: " ").first, let slash = token.firstIndex(of: "/") else { return nil }
        let version = token[token.index(after: slash)...]
        return version.first?.isNumber == true ? String(version) : nil
    }

    public func events() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        let id = UUID()
        let connected = state.withLock { state -> Bool? in
            guard !state.stopped else { return nil }
            state.subscribers[id] = continuation
            return state.connection != nil
        }
        guard let connected else {
            continuation.finish()
            return stream
        }
        if connected { continuation.yield(.connected) }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func request(_ method: String, _ params: JSONValue = .object([:])) async throws -> JSONValue {
        try await connection().request(method, params)
    }

    func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue {
        guard let timeout else { return try await request(method, params) }
        guard let current = state.withLock({ $0.connection }) else { throw AgentError.unavailable("Codex is disconnected.") }
        return try await current.request(method, params, timeout: timeout)
    }

    /// `CodexConnection.post` on the connection that is up, once the app-server has taken all earlier messages; throws
    /// without a connection.
    func post(_ method: String, _ params: JSONValue, timeout: Duration) async throws -> @Sendable () async throws -> JSONValue {
        guard let current = state.withLock({ $0.connection }) else { throw AgentError.unavailable("Codex is disconnected.") }
        try await current.flush()
        return try await current.post(method, params, timeout: timeout)
    }

    public func respond(to id: JSONValue, result: JSONValue) async throws {
        try await connection().respond(to: id, result: result)
    }

    // Server request IDs start over on every connection. Never wait for a new connection to send an approval.
    func respond(to id: JSONValue, result: JSONValue, on connectionID: UUID) async throws {
        guard let current = state.withLock({ $0.connection }), current.id == connectionID else {
            throw AgentError.requestGone(id: RequestMapper.requestID(id))
        }
        try await current.respond(to: id, result: result)
    }

    private func connection() async throws -> CodexConnection {
        start()
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let outcome = state.withLock { state -> Result<CodexConnection, Error>? in
                if let connection = state.connection { return .success(connection) }
                if state.stopped { return .failure(AgentError.unavailable("Codex client stopped")) }
                if !state.connecting {
                    return .failure(AgentError.unavailable(state.lastFailure ?? "not connected to the Codex app-server"))
                }
                state.waiters[id] = continuation
                return nil
            }
            if let outcome { continuation.resume(with: outcome) }
        }
    }

    private func supervise() async {
        var backoff = initialBackoff
        while !Task.isCancelled {
            state.withLock { $0.connecting = true }
            do {
                try await connect()
            } catch let error as Disconnected {
                log("codex: disconnected: \(error.reason)")
                fail(error.reason)
                backoff = initialBackoff
            } catch let error as CodexServerAbsent {
                fail(error.reason, absent: true, orphan: orphanedDaemon())
                backoff = initialBackoff
                guard (try? await sleep(backoff)) != nil else { return }
                continue
            } catch {
                let reason = Self.reason(error)
                log("codex: connection failed: \(reason)")
                fail(reason)
            }
            guard (try? await sleep(backoff)) != nil else { return }
            backoff = min(backoff * 2, maxBackoff)
        }
    }

    /// Opens a channel, performs the handshake, publishes the connection once `initialized` went out, and throws
    /// `Disconnected` when it ends.
    private func connect() async throws {
        let channel = try await transport.connect()
        let connection = CodexConnection(channel: channel, log: log)
        // `run` must read while the handshake waits for its reply; it keeps running as the connection reader.
        let reader = Task { [weak self] in
            await connection.run { [weak self] inbound in self?.dispatch(inbound, on: connection) }
        }
        do {
            let reply = try await connection.request("initialize", [
                "clientInfo": ["name": .string(clientName), "title": .string(clientTitle), "version": .string(clientVersion)],
                "capabilities": ["experimentalApi": true],
            ])
            state.withLock { $0.userAgent = reply["userAgent"]?.stringValue ?? "" }
            if let mismatch = versionMismatch { log("codex: \(mismatch)") }
            try await connection.notify("initialized")
        } catch {
            reader.cancel()
            connection.close(Self.reason(error))
            throw AgentError.unavailable("Codex app-server handshake failed: \(Self.reason(error))")
        }
        publish(connection)
        let reason = await reader.value
        throw Disconnected(reason: reason)
    }

    private struct Disconnected: Error { var reason: String }

    private func publish(_ connection: CodexConnection) {
        let (waiters, subscribers) = state.withLock { state in
            state.connection = connection
            state.connecting = false
            state.lastFailure = nil
            defer { state.waiters = [:] }
            return (Array(state.waiters.values), Array(state.subscribers.values))
        }
        for waiter in waiters { waiter.resume(returning: connection) }
        for subscriber in subscribers { subscriber.yield(.connected) }
    }

    private func fail(_ reason: String, absent: Bool = false, orphan: Int32? = nil) {
        let (waiters, subscribers, wasConnected) = state.withLock { state in
            let wasConnected = state.connection != nil
            state.connection = nil
            state.connecting = false
            state.lastFailure = reason
            state.absent = absent
            state.orphan = orphan
            defer { state.waiters = [:] }
            return (Array(state.waiters.values), Array(state.subscribers.values), wasConnected)
        }
        for waiter in waiters { waiter.resume(throwing: AgentError.unavailable(reason)) }
        if wasConnected || !subscribers.isEmpty {
            for subscriber in subscribers { subscriber.yield(.disconnected(reason)) }
        }
    }

    private func dispatch(_ inbound: CodexInbound, on connection: CodexConnection) {
        let event: Event
        switch inbound {
        case let .notification(method, params):
            event = .notification(method: method, params: params)
        case let .request(id, method, params):
            guard Self.handledRequests.contains(method) else {
                log("codex: declined unknown server request \(method)")
                Task { [clientTitle] in try? await connection.respondError(to: id, code: -32601, message: "\(clientTitle) does not handle \(method)") }
                return
            }
            guard params["threadId"]?.stringValue != nil else {
                log("codex: rejected server request \(method) without a threadId")
                Task { [clientTitle] in try? await connection.respondError(to: id, code: -32602, message: "\(clientTitle) needs a threadId for \(method)") }
                return
            }
            event = .request(id: id, method: method, params: params, connectionID: connection.id)
        }
        for subscriber in state.withLock({ Array($0.subscribers.values) }) { subscriber.yield(event) }
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case let AgentError.unavailable(reason): reason
        case let error as Disconnected: error.reason
        case let error as CodexServerError: error.message
        case let error as CodexServerAbsent: error.reason
        default: error.localizedDescription
        }
    }
}
