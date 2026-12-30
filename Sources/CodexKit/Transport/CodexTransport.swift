import AgentKit
import Foundation

/// Byte-level link to one Codex app-server: opens connections that carry JSON-RPC messages as WebSocket text frames.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `connect()` returns an open channel. It throws `CodexServerAbsent` when no app-server listens at the endpoint
///   (socket missing, connection refused), and `AgentError.unavailable` with the reason when a server is there but the
///   connection fails (upgrade refused, timeout).
/// - Each call opens an independent connection.
public protocol CodexTransport: Sendable {
    func connect() async throws -> any CodexChannel
}

/// No Codex app-server listens at the endpoint of a `CodexTransport`; `reason` names the endpoint and what was found.
public struct CodexServerAbsent: Error, LocalizedError, Sendable, Hashable {
    public var reason: String

    public init(reason: String) { self.reason = reason }

    public var errorDescription: String? { reason }
}

/// One open connection to a Codex app-server.
///
/// Contract:
/// - `messages()` may be called once; the stream yields each inbound text message in order, finishes normally when the
///   server closes the connection (close frame or end of file) and with `AgentError.unavailable` on a read or framing
///   failure. Cancelling the consuming task closes the channel.
/// - `send` writes one text message; calls awaited one after another reach the server in call order. Throws
///   `AgentError.unavailable` once the channel is closed.
/// - `flush` returns once the server has taken every message sent before, which a suspended server may never do. Throws
///   `CancellationError` in a cancelled task.
/// - `close` is idempotent and finishes `messages()`.
public protocol CodexChannel: Sendable {
    func messages() -> AsyncThrowingStream<Data, Error>
    func send(_ message: Data) async throws
    func flush() async throws
    func close()
}
