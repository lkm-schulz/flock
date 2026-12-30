import AgentKit
import Foundation
@testable import HerdrViewUI
import Observation
import ShellKit
import Synchronization
import Testing

@MainActor @Suite struct SessionActivitiesTests {
    private let watched = AgentSessionID(kind: .codex, value: "t1")
    private let other = AgentSessionID(kind: .codex, value: "t2")

    private func notifies(_ read: () -> Void, _ change: () -> Void) -> Bool {
        let notified = Mutex(false)
        withObservationTracking(read) { notified.withLock { $0 = true } }
        change()
        return notified.withLock { $0 }
    }

    @Test func returnsTheLatestActivityOfTheSession() {
        let store = SessionActivities()
        #expect(store.activity(of: watched) == nil)
        #expect(store.activity(of: nil) == nil)
        store.update([watched: SessionActivity(phase: .working)], of: .codex)
        #expect(store.activity(of: watched) == SessionActivity(phase: .working))
        store.update([:], of: .codex)
        #expect(store.activity(of: watched) == nil)
    }

    @Test func notifiesOnlyReadersOfAChangedSession() {
        let store = SessionActivities()
        store.update([watched: SessionActivity(phase: .working), other: SessionActivity(phase: .idle)], of: .codex)
        let otherChanges = [watched: SessionActivity(phase: .working), other: SessionActivity(phase: .working)]
        #expect(!notifies({ _ = store.activity(of: watched) }, { store.update(otherChanges, of: .codex) }))
        let ownChange = [watched: SessionActivity(phase: .waitingForBackgroundAgents(2)), other: SessionActivity(phase: .working)]
        #expect(notifies({ _ = store.activity(of: watched) }, { store.update(ownChange, of: .codex) }))
    }

    @Test func updateOfAnotherKindKeepsTheSession() {
        let store = SessionActivities()
        store.update([watched: SessionActivity(phase: .working)], of: .codex)
        #expect(!notifies({ _ = store.activity(of: watched) }, { store.update([:], of: .claude) }))
        #expect(store.activity(of: watched) == SessionActivity(phase: .working))
    }

    @Test func waitingForBackgroundAgentsShowsWorkingAndAwaitingUserWins() {
        #expect(PaneActivity.Reported(SessionActivity(phase: .waitingForBackgroundAgents(1))) == .working)
        #expect(PaneActivity.Reported(SessionActivity(phase: .idle)) == .idle)
        #expect(PaneActivity.Reported(SessionActivity(phase: .idle, awaitsUser: true)) == .waitingOnUser)
    }
}
