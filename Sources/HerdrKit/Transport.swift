import Foundation

/// Failure of a Herdr operation. Every case carries the text shown to the user.
public enum HerdrError: Error, Sendable, Hashable, LocalizedError {
    /// Herdr is not reachable: binary or socket missing, server not running.
    case unavailable(String)
    /// The server answered with `{"error":{"code","message"}}`.
    case server(code: String, message: String)
    /// Reply or event did not match the expected schema.
    case decoding(String)
    /// I/O failure on an established connection (broken pipe, process exit without reply).
    case transport(String)
    /// The transport does not offer this method.
    case unsupported(String)
    /// The server speaks an API protocol other than `HerdrClient.protocolVersion`.
    case incompatible(version: String, protocolVersion: Int)
    /// Placeholder implementation; the named component is not built yet.
    case notImplemented(String)

    public var errorDescription: String? {
        switch self {
        case let .unavailable(detail): "Herdr unavailable: \(detail)"
        case let .server(code, message): "Herdr error \(code): \(message)"
        case let .decoding(detail): "Unexpected Herdr reply: \(detail)"
        case let .transport(detail): "Herdr connection failed: \(detail)"
        case let .unsupported(detail): "Not supported by this Herdr transport: \(detail)"
        case let .incompatible(version, protocolVersion):
            "Herdr \(version) speaks API protocol \(protocolVersion); HerdrView supports protocol \(HerdrClient.protocolVersion)"
        case let .notImplemented(detail): "Not implemented yet: \(detail)"
        }
    }
}

extension HerdrError {
    /// Whether the server rejected `method` as unknown: `unknown_method`, or the `invalid_request` reply of Herdr
    /// 0.9.5, whose message names the method as an unknown variant (`unknown variant `pane.mark_seen`, expected ...`).
    public func isUnknownMethod(_ method: String) -> Bool {
        guard case let .server(code, message) = self else { return false }
        switch code {
        case "unknown_method": return true
        case "invalid_request": return message.contains("unknown variant `\(method)`")
        default: return false
        }
    }
}

/// Wire-level connection to one Herdr server (API protocol 22).
///
/// Contract:
/// - Thread safety: implementations are `Sendable`; any method may be called concurrently from any task.
/// - `request` sends `{"id","method","params"}` and returns the reply `result` object unchanged.
///   Error replies throw `HerdrError.server`; connection failures throw `HerdrError.unavailable` or `.transport`.
///   Concurrent requests may complete in any order; each reply is matched to its request by `id`.
///   Cancelling the calling task abandons the wait; the request may still take effect on the server.
/// - `subscribe` returns only after the server confirmed the subscription (`subscription_started`), so a
///   `session.snapshot` requested afterwards observes every change that the stream does not deliver (no gap).
///   The stream delivers events in server order, buffers without bound, and never finishes normally: it finishes with
///   an error when the connection drops, and stops when the consuming task is cancelled.
///   A server lag notice arrives as an event named `events_lost`.
/// - Each `subscribe` call opens an independent subscription.
public protocol HerdrTransport: Sendable {
    func request(method: String, params: JSONValue) async throws -> JSONValue
    func subscribe(_ subscriptions: [HerdrSubscription]) async throws -> AsyncThrowingStream<HerdrRawEvent, Error>
}
