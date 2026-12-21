import Foundation
@testable import HerdrKit
import Testing
import TestSupport

/// Events and snapshots recorded from a throwaway herdr 0.9.5 session (`Fixtures/herdr-session-steps.json`):
/// each step ran one change and kept the events it produced plus the `session.snapshot` taken afterwards.
struct RecordedSession {
    struct Step {
        var name: String
        var events: [HerdrRawEvent]
        var snapshot: SessionSnapshot
    }

    var initial: SessionSnapshot
    var steps: [Step]

    static func load() throws -> RecordedSession {
        let url = try #require(Bundle.module.url(forResource: "herdr-session-steps", withExtension: "json", subdirectory: "Fixtures"))
        let json = try JSONValue.parse(Data(contentsOf: url))
        let steps = try #require(json["steps"]?.arrayValue).map { step in
            try Step(
                name: #require(step["name"]?.stringValue),
                events: #require(step["events"]?.arrayValue).map { line in
                    try HerdrRawEvent(name: #require(line["event"]?.stringValue), data: line["data"] ?? .null)
                },
                snapshot: #require(step["snapshot"]).decode(SessionSnapshot.self)
            )
        }
        return try RecordedSession(initial: #require(json["initial"]).decode(SessionSnapshot.self), steps: steps)
    }
}

@Suite struct SessionReducerTests {
    /// Steps where Herdr sends too little to derive the next snapshot.
    static let resyncSteps: Set<String> = [
        "agent reports working", // agent detection: session ref and sequence numbers only in a snapshot
        "agent released",
        "close focused tab", // focus moves without focus events
        "close focused workspace",
    ]
    /// Herdr emits no event for a pane rename.
    static let silentSteps: Set<String> = ["rename pane"]

    @Test func replaysRecordedSession() throws {
        let session = try RecordedSession.load()
        var previous = session.initial
        for step in session.steps {
            let events = try step.events.map(HerdrEvent.init)
            var state: SessionSnapshot? = previous
            for event in events {
                guard let current = state else { break }
                switch SessionReducer.reduce(current, event) {
                case let .applied(next): state = next
                case .needsResync: state = nil
                }
            }
            if Self.resyncSteps.contains(step.name) {
                #expect(state == nil, "\(step.name): expected resync")
            } else if Self.silentSteps.contains(step.name) {
                #expect(events.isEmpty, "\(step.name): Herdr now emits events; drop it from silentSteps")
            } else {
                let state = try #require(state, "\(step.name): unexpected resync")
                #expect(state.normalized == step.snapshot.normalized, "\(step.name)")
            }
            previous = step.snapshot
        }
    }

    /// Events received between subscribing and loading the snapshot are applied on top of it.
    @Test func reapplyingStepEventsKeepsSnapshot() throws {
        let session = try RecordedSession.load()
        for step in session.steps where !Self.resyncSteps.contains(step.name) {
            var state = step.snapshot
            for event in try step.events.map(HerdrEvent.init) {
                guard case let .applied(next) = SessionReducer.reduce(state, event) else {
                    Issue.record("\(step.name): resync on reapply")
                    break
                }
                state = next
            }
            #expect(state.normalized == step.snapshot.normalized, "\(step.name)")
        }
    }

    @Test func resyncsWhenEventsWereLost() {
        #expect(SessionReducer.reduce(Fixtures.snapshot, .eventsLost) == .needsResync)
        #expect(SessionReducer.reduce(Fixtures.snapshot, .unknown(name: "plugin_ping")) == .needsResync)
    }

    @Test func resyncsOnEventForUnknownParent() {
        let event = HerdrEvent.tabRenamed(TabID(rawValue: "w9:t1"), label: "x")
        #expect(SessionReducer.reduce(Fixtures.snapshot, event) == .needsResync)
    }

    @Test func ignoresStatusOfClosedPane() {
        let event = HerdrEvent.agentStatusChanged(PaneID(rawValue: "w9:p1"), status: .working)
        #expect(SessionReducer.reduce(Fixtures.snapshot, event) == .applied(Fixtures.snapshot))
    }

    @Test func aggregatesMostUrgentStatus() {
        #expect(AgentStatus.aggregate([.idle, .done, .working]) == .done)
        #expect(AgentStatus.aggregate([.done, .blocked]) == .blocked)
        #expect(AgentStatus.aggregate([]) == .unknown)
    }
}

extension SessionSnapshot {
    /// Server array order carries no meaning (display order comes from `number`); sort for comparison.
    var normalized: SessionSnapshot {
        var copy = self
        copy.workspaces.sort { $0.id < $1.id }
        copy.tabs.sort { $0.id < $1.id }
        copy.panes.sort { $0.id < $1.id }
        copy.layouts.sort { $0.tabID < $1.tabID }
        copy.agents.sort { $0.id < $1.id }
        return copy
    }
}
