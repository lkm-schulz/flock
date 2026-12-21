import Foundation
import HerdrKit
import NotifyKit
import Synchronization
import Testing

/// Claim source answering each `claim()` with the next scripted outcome; a granted claim lasts until `drop()`.
private final class ScriptedClaims: NotificationClaimSource {
    enum Outcome { case grant, fail(HerdrError) }

    private let state: Mutex<(outcomes: [Outcome], live: [AsyncThrowingStream<Never, Error>.Continuation], ended: Int)>

    init(_ outcomes: [Outcome]) {
        state = Mutex((outcomes, [], 0))
    }

    var ended: Int { state.withLock { $0.ended } }

    func claim() async throws -> AsyncThrowingStream<Never, Error> {
        let outcome = state.withLock { $0.outcomes.isEmpty ? Outcome.grant : $0.outcomes.removeFirst() }
        if case let .fail(error) = outcome { throw error }
        let (stream, continuation) = AsyncThrowingStream<Never, Error>.makeStream()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.ended += 1 } }
        state.withLock { $0.live.append(continuation) }
        return stream
    }

    /// The server drops every live claim.
    func drop() {
        let live = state.withLock { state in defer { state.live = [] }; return state.live }
        for claim in live { claim.finish(throwing: HerdrError.transport("closed")) }
    }
}

@MainActor
private final class Reports {
    var states: [NotificationOwnership] = []
}

@MainActor
@Suite struct NotificationOwnershipTests {
    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func reclaimsAfterDropAndEndsClaimOnCancel() async {
        let source = ScriptedClaims([.grant, .grant])
        let reports = Reports()
        let task = Task { await NotificationOwnership.keep(source, retryDelay: .milliseconds(10)) { reports.states.append($0) } }
        await waitFor { reports.states == [.claimed] }
        source.drop()
        await waitFor { reports.states.count == 3 }
        #expect(reports.states == [.claimed, .unavailable(HerdrError.transport("closed").localizedDescription), .claimed])
        task.cancel()
        await task.value
        #expect(reports.states.last == .idle)
        #expect(source.ended == 2, "cancelling ends the live claim")
    }

    @Test func reportsStockHerdrAsUnsupported() async {
        let rejection = HerdrError.server(code: "invalid_request", message: "unknown variant `notification.claim`, expected one of `ping`")
        let source = ScriptedClaims([.fail(rejection), .grant])
        let reports = Reports()
        let task = Task {
            await NotificationOwnership.keep(source, retryDelay: .milliseconds(10), maxBackoff: .milliseconds(20)) {
                reports.states.append($0)
            }
        }
        await waitFor { reports.states.count == 2 }
        #expect(reports.states == [.unsupported, .claimed], "asks again, so a server with the method is claimed")
        task.cancel()
        await task.value
    }
}
