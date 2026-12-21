import Foundation

/// Hands agent notifications of a Herdr server to this app: while a claim lasts, Herdr shows no agent toast in any
/// delivery and plays no agent sound (`notification.claim`, local Herdr build only; `docs/research/herdr.md`).
///
/// Contract:
/// - `claim()` returns once the server confirmed the claim. The claim lasts while the returned stream runs: the stream
///   yields nothing, finishes with an error when the connection to the server drops (server exit, restart, handoff),
///   and terminating the stream (cancelling the consuming task) ends the claim. Exit of this process ends the claim too,
///   since the claim lives on the connection.
/// - A server without the method (stock Herdr) throws `HerdrError.server`, for which `isUnknownMethod("notification.claim")` is true; other
///   failures throw `HerdrError.unavailable` or `.transport`.
public protocol NotificationClaimSource: Sendable {
    func claim() async throws -> AsyncThrowingStream<Never, Error>
}

/// `NotificationClaimSource` on the Herdr API socket; each claim holds one connection.
public struct HerdrNotificationClaims: NotificationClaimSource {
    public let transport: HerdrSocketTransport

    public init(transport: HerdrSocketTransport) {
        self.transport = transport
    }

    public func claim() async throws -> AsyncThrowingStream<Never, Error> {
        try await transport.hold(method: "notification.claim", params: [:])
    }
}
