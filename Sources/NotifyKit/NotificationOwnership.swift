import Foundation
import HerdrKit

/// Whether HerdrView holds the agent notifications of the Herdr server (`NotificationClaimSource`).
public enum NotificationOwnership: Sendable, Hashable {
    /// No claim attempted yet, or the app does not want one (its notifications and sound are off).
    case idle
    /// Herdr stays quiet while the app notifies.
    case claimed
    /// The server lacks `notification.claim` (stock Herdr); terminal Herdr notifies too.
    case unsupported
    /// The claim failed or dropped; retried.
    case unavailable(String)

    /// Keeps a claim on `source` until the calling task is cancelled, which ends the claim, and reports every change
    /// of ownership to `report`.
    ///
    /// A claim that drops (server restart, handoff) is made again after `retryDelay`; failures back off doubling up to
    /// `maxBackoff`. A server without the method is asked again after `maxBackoff`, so a server replaced by a Herdr build
    /// with the method is claimed within that time.
    public static func keep(
        _ source: any NotificationClaimSource, retryDelay: Duration = .milliseconds(500), maxBackoff: Duration = .seconds(30),
        report: @Sendable @MainActor (NotificationOwnership) -> Void
    ) async {
        var backoff = retryDelay
        while !Task.isCancelled {
            let state: NotificationOwnership
            do {
                let claim = try await source.claim()
                await report(.claimed)
                backoff = retryDelay
                for try await _ in claim {}
                state = .unavailable("claim connection ended")
            } catch is CancellationError {
                break
            } catch let error as HerdrError where error.isUnknownMethod("notification.claim") {
                state = .unsupported
                backoff = maxBackoff
            } catch {
                state = .unavailable(error.localizedDescription)
            }
            if Task.isCancelled { break }
            await report(state)
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, maxBackoff)
        }
        await report(.idle)
    }
}
