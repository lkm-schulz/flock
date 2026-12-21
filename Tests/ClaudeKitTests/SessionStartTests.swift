@testable import ClaudeKit
import Foundation
import HerdrKit
import Testing
import TestSupport

@Suite struct SessionStartTests {
    static let pane = PaneID(rawValue: "w1:p2")
    static let cleared = ClaudeSessionID(rawValue: "99999999-2222-3333-4444-555555555555")

    /// `Fixtures.snapshot` with `session` as the Claude session of `pane`.
    static func snapshot(session: ClaudeSessionID) -> SessionSnapshot {
        var snapshot = Fixtures.snapshot
        let reference = AgentSessionRef(source: "herdr:claude", agent: "claude", kind: "id", value: session.rawValue)
        snapshot.agents = snapshot.agents.map { agent in
            var agent = agent
            if agent.id == pane { agent.session = reference }
            return agent
        }
        return snapshot
    }

    static func report(_ session: ClaudeSessionID = cleared, pane: PaneID = pane) -> SessionStartReport {
        SessionStartReport(pane: pane, session: session, at: Date())
    }

    @Test @MainActor func sessionStartReloadsSnapshotUntilHerdrShowsTheNewSession() async throws {
        let store = FakeHerdrSessionStore()
        // Herdr records the new session a moment after the hook ran: the first reload still shows the old one.
        store.onRefresh = { store in
            if store.refreshes >= 2 { store.snapshot = Self.snapshot(session: Self.cleared) }
        }
        let source = FakeSessionStartSource()
        let task = Task { await followSessionStarts(source, store: store, interval: .milliseconds(5)) }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(5)
        // The stream registers once the task runs; until then a sent report reaches nobody.
        while store.refreshes == 0, Date() < deadline {
            source.send([Self.report()])
            try await Task.sleep(for: .milliseconds(10))
        }
        while store.snapshot.agent(in: Self.pane)?.claudeSession != Self.cleared, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.snapshot.agent(in: Self.pane)?.claudeSession == Self.cleared)
        // Once Herdr shows the session, reloading stops.
        let settled = store.refreshes
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.refreshes == settled)
    }

    @Test func expectationEndsWhenConfirmedPaneGoneOrTimedOut() {
        let now = Date()
        let old = Fixtures.snapshot, new = Self.snapshot(session: Self.cleared)
        var sync = PaneSessionSync(timeout: 5)
        /// `needsRefresh` for each snapshot in turn.
        func refreshes(_ snapshots: SessionSnapshot..., at time: Date = now) -> [Bool] {
            snapshots.map { sync.needsRefresh($0, now: time) }
        }
        #expect(refreshes(old) == [false])

        sync.expect([Self.report()], now: now)
        // Confirmed once is enough: the snapshot may move on to a later session.
        #expect(refreshes(old, new, old) == [true, false, false])

        sync.expect([Self.report()], now: now)
        #expect(refreshes(old, at: now.addingTimeInterval(5)) == [false])

        sync.expect([Self.report(pane: PaneID(rawValue: "w9:p9"))], now: now)
        #expect(refreshes(old) == [false])

        // A later report of the same pane replaces the earlier expectation.
        sync.expect([Self.report(ClaudeSessionID(rawValue: "x"))], now: now)
        sync.expect([Self.report()], now: now)
        #expect(refreshes(new) == [false])
    }

    @Test func decodesReportFiles() {
        let report = FilePaneSessionSource.decode(Data(#"{"pane":"w1:p2","session":"s2","socket":"/tmp/h.sock","ts":12.5}"#.utf8))
        #expect(report == SessionStartReport(
            pane: PaneID(rawValue: "w1:p2"), session: "s2", socket: "/tmp/h.sock", at: Date(timeIntervalSince1970: 12.5)
        ))
        #expect(FilePaneSessionSource.decode(Data(#"{"pane":"w1:p2","ts":1}"#.utf8)) == nil)
        #expect(FilePaneSessionSource.decode(Data("{".utf8)) == nil)
    }
}
