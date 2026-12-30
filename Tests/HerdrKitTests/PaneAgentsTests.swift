import Foundation
import HerdrKit
import Observation
import Synchronization
import Testing
import TestSupport

@MainActor @Suite struct PaneAgentsTests {
    private let watched = PaneID(rawValue: "w1:p2")
    private let other = PaneID(rawValue: "w1:p9")

    /// The fixture with a second agent in pane `other`.
    private func snapshot(watchedTitle: String? = nil, otherTitle: String = "other") throws -> SessionSnapshot {
        var snapshot = Fixtures.snapshot
        let index = try #require(snapshot.agents.firstIndex { $0.id == watched })
        if let watchedTitle { snapshot.agents[index].terminalTitle = watchedTitle }
        var second = snapshot.agents[index]
        second.id = other
        second.terminalTitle = otherTitle
        snapshot.agents.append(second)
        return snapshot
    }

    /// Whether `read` is notified by `change`.
    private func notifies(_ read: () -> Void, _ change: () -> Void) -> Bool {
        let notified = Mutex(false)
        withObservationTracking(read) { notified.withLock { $0 = true } }
        change()
        return notified.withLock { $0 }
    }

    @Test func returnsTheAgentOfTheLatestSnapshot() throws {
        let agents = PaneAgents(try snapshot())
        #expect(agents.agent(in: watched)?.id == watched)
        agents.update(try snapshot(watchedTitle: "new"))
        #expect(agents.agent(in: watched)?.terminalTitle == "new")
        #expect(agents.agent(in: PaneID(rawValue: "w9:p1")) == nil)
    }

    @Test func changeOfAnotherPaneDoesNotNotify() throws {
        let agents = PaneAgents(try snapshot())
        let next = try snapshot(otherTitle: "spinner frame")
        #expect(!notifies({ _ = agents.agent(in: watched) }, { agents.update(next) }))
    }

    @Test func changeOfTheReadPaneNotifies() throws {
        let agents = PaneAgents(try snapshot())
        let next = try snapshot(watchedTitle: "spinner frame")
        #expect(notifies({ _ = agents.agent(in: watched) }, { agents.update(next) }))
    }

    @Test func paneThatLeavesAndComesBackNotifiesItsReader() throws {
        let agents = PaneAgents(try snapshot())
        var without = try snapshot()
        without.agents.removeAll { $0.id == watched }
        #expect(notifies({ _ = agents.agent(in: watched) }, { agents.update(without) }))
        #expect(agents.agent(in: watched) == nil)
        let back = try snapshot()
        #expect(notifies({ _ = agents.agent(in: watched) }, { agents.update(back) }))
        #expect(agents.agent(in: watched)?.id == watched)
    }

    @Test func unreadPaneStartsFromTheLatestSnapshot() throws {
        let agents = PaneAgents()
        agents.update(try snapshot(watchedTitle: "late"))
        #expect(agents.agent(in: watched)?.terminalTitle == "late")
    }
}
