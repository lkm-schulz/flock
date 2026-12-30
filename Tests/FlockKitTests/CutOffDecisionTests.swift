import AgentKit
@testable import FlockKit
import Foundation
import Testing

@MainActor struct CutOffDecisionTests {
    /// Background service with interrupted sessions `a`, `b`, and `c`, and an uninterrupted `worker`.
    @MainActor private final class Service {
        var catalog = Catalog()
        var log: [String] = []
        /// Runs while the service handles a command.
        var during: (String) throws -> Void = { _ in }
        var refusesDismissal = false
        var retry: (@MainActor () -> Void)?
        let decision: CutOffDecision

        init(_ cause: CutOffDecision.Cause = .serviceStop) {
            decision = CutOffDecision(cause: cause, lifetime: { PromptCacheLifetime() })
            let sessions = ["a", "b", "c", "worker"].map {
                var session = Catalog.Session(id: "Flock/" + $0, name: $0, provider: "claude", terminalID: "", status: "idle")
                if $0 != "worker" { session.turn = .interrupted }
                return session
            }
            catalog.workspaces = [.init(id: "Flock/w", name: "w", sessions: sessions)]
            publish()
            decision.receive(Dictionary(uniqueKeysWithValues: ["a", "b", "c"].map {
                var status = SessionStatus()
                status.idleSince = Date(timeIntervalSinceNow: -300)
                return ("Flock/" + $0, status)
            }))
        }

        func publish() { decision.update(catalog) }

        func change(_ name: String, _ change: (inout Catalog.Session) -> Void) {
            try? catalog.update("Flock/" + name, change)
            publish()
        }

        func check(_ name: String, _ value: Bool) {
            guard let index = decision.choices.choices.firstIndex(where: { $0.id == "Flock/" + name }) else { return }
            decision.choices.choices[index].resumes = value
        }

        var checked: [String] { decision.choices.resumed.map { String($0.dropFirst("Flock/".count)) } }

        @discardableResult
        func decide(resuming ids: [String]? = nil) -> Task<Void, Never>? {
            decision.decide(resuming: ids ?? decision.choices.resumed, perform: { [self] command in
                switch command {
                case .continueInterrupted(let id):
                    let name = String(id.dropFirst("Flock/".count))
                    log.append("continue " + name)
                    await Task.yield()
                    try during(name)
                    change(name) { $0.turn = .running }
                case .dismissInterrupted(let ids):
                    log.append("dismiss " + ids.map { String($0.dropFirst("Flock/".count)) }.joined(separator: " "))
                    if refusesDismissal { throw RuntimeError("Disk full") }
                    for id in ids { try catalog.update(id) { $0.turn = nil } }
                    publish()
                default: Issue.record("Unexpected command")
                }
            }, signIn: { [self] _, step in retry = step })
        }
    }

    @Test func choicesAndReasonsSurviveAReconnectAndEndWithTheTurn() async throws {
        let service = Service()
        #expect(service.checked == ["a", "b", "c"])
        service.check("c", false)
        service.during = { if $0 == "b" { throw RuntimeError("No answer") } }
        // `c` is dismissed by the request, so only `b` fails and stays.
        service.change("c") { $0.status = "disconnected" }
        await service.decide()?.value
        let b = "Flock/b"
        #expect(service.log == ["continue a", "continue b"])
        #expect(service.decision.issues == [b: "Couldn’t continue session: No answer"])
        service.check("b", false)
        service.change("b") { $0.status = "connecting" }
        #expect(service.decision.entries.isEmpty)
        // The service leaves the session out until the list is complete again.
        service.decision.receive([:])
        for name in ["b", "c"] { service.change(name) { $0.status = "idle" } }
        #expect(service.decision.choices.stopped == [b, "Flock/c"])
        #expect(service.decision.issues[b] != nil)

        service.change("b") { $0.turn = nil }
        #expect(service.decision.issues.isEmpty && service.decision.statuses[b] == nil)
    }

    /// The turn runs from the prompt until the agent refuses it.
    @Test func choiceSurvivesAFailedPrompt() async throws {
        let service = Service()
        service.decision.receive(["Flock/b": SessionStatus()])
        #expect(service.checked == ["a", "c"])
        service.check("b", true)
        service.during = { name in
            guard name == "b" else { return }
            service.change("b") { $0.turn = .running }
            service.change("b") { $0.turn = .interrupted }
            throw RuntimeError("No answer")
        }
        await service.decide(resuming: ["Flock/b"])?.value
        #expect(service.checked == ["b"] && service.decision.issues["Flock/b"] != nil)
    }

    @Test func dismissedSessionIsNeverContinued() async throws {
        let service = Service()
        service.during = { if $0 == "a" { service.change("b") { $0.turn = nil } } }
        let request = try #require(service.decide())
        #expect(service.decision.progress == .resuming)
        #expect(service.decide(resuming: []) == nil)
        await request.value
        #expect(service.log == ["continue a", "continue c"])
        #expect(service.decision.progress == nil && service.decision.pending == nil)
    }

    @Test func retryAfterSignInShowsProgressAndSkipsDismissedSessions() async throws {
        let service = Service()
        service.during = { _ in throw SignInRequired(kind: .claude, agent: "Claude Code", restart: false) }
        await service.decide()?.value
        // One window for all sessions of the agent. The user can decline, so the skipped sessions show the reason too.
        #expect(service.log == ["continue a"])
        #expect(Set(service.decision.issues.keys) == ["Flock/a", "Flock/b", "Flock/c"])
        #expect(Set(service.decision.issues.values).count == 1 && service.decision.progress == nil)
        await service.decide(resuming: ["Flock/a", "Flock/c"])?.value
        service.log = []
        service.during = { _ in }
        let retry = try #require(service.retry)
        retry()
        #expect(service.decision.progress == .resuming)
        while service.decision.progress != nil { await Task.yield() }
        #expect(service.log == ["continue a", "continue c"])
        #expect(service.decision.entries.isEmpty && service.decision.issues.isEmpty)
    }

    @Test func failedDismissalShowsTheReason() async {
        let service = Service()
        service.refusesDismissal = true
        await service.decide(resuming: [])?.value
        #expect(service.decision.issues.count == 3)
        #expect(service.decision.issues["Flock/a"] == "Couldn’t dismiss session: Disk full")
    }

    @Test func everyWakeSetsUntouchedChoicesAgain() async throws {
        let service = Service(.sleep)
        service.catalog.sleptBeforeDecision = 60
        service.change("worker") { $0.pause = .init(idleSince: nil, cachedUntil: Date(timeIntervalSinceNow: 0.2)) }
        #expect(service.checked == ["worker"])
        try await Task.sleep(for: .milliseconds(250))
        service.publish()
        #expect(service.checked == ["worker"])
        service.catalog.sleptBeforeDecision = 120
        service.publish()
        #expect(service.checked.isEmpty)
    }

    @Test func pausedSessionsKeepChoicesAndProblems() async throws {
        let service = Service(.sleep)
        #expect(service.decision.entries.isEmpty)
        service.catalog.sleptBeforeDecision = 7_200
        service.change("worker") { $0.pause = .init(idleSince: nil, cachedUntil: Date(timeIntervalSinceNow: 600), problem: "No answer") }
        #expect(service.checked == ["worker"])
        #expect(service.decision.issues == ["Flock/worker": "Couldn’t stop session: No answer"])
        let failure = service.decision.decide(resuming: [], perform: { _ in throw RuntimeError("Timed out") })
        #expect(service.decision.progress == .ending)
        await failure?.value
        #expect(service.decision.issue == "Couldn’t end the pause: Timed out" && service.checked == ["worker"])
        service.catalog.sleptBeforeDecision = nil
        service.change("worker") { $0.pause = nil }
        #expect(service.decision.issue == nil && service.decision.issues.isEmpty)
    }
}
