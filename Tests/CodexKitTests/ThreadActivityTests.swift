import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct ThreadActivityTests {
    static let root = "01a27995-8e1a-7530-ab2e-19919fdbcf2c"
    static let child = "01a27995-941e-7041-8b8d-6c7d5ae3fc81"

    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    private func status(_ thread: String, _ type: String, flags: String = "[]") throws -> (String, JSONValue) {
        ("thread/status/changed", try json(#"{"threadId":"\#(thread)","status":{"type":"\#(type)","activeFlags":\#(flags)}}"#))
    }

    private func attached() -> ThreadActivity {
        var activity = ThreadActivity(rootThreadID: Self.root)
        activity.rootStatus(WireThreadStatus(type: "idle"))
        return activity
    }

    /// `review/start` (0.177.4, live capture): the inner turn of the review starts for the outer turn and never
    /// completes; only the outer turn does.
    @Test func reviewEndsWithItsOuterTurn() throws {
        var activity = attached()
        let started = try json(#"{"threadId":"\#(Self.root)","turn":{"id":"inner","rootTurnId":"outer","status":"inProgress","items":[]}}"#)
        _ = try activity.handle(method: "turn/started", params: started)
        #expect(activity.phase == .working)
        let completed = try json(#"{"threadId":"\#(Self.root)","turn":{"id":"outer","status":"completed","items":[]}}"#)
        _ = try activity.handle(method: "turn/completed", params: completed)
        #expect(activity.phase == .idle)
    }

    /// Q12 lab capture: the root turn spawns a subagent and completes; the child turn runs while the root is idle,
    /// which Herdr reports as idle.
    @Test func subagentTurnAfterTheRootTurnWaitsForTheAgent() throws {
        var activity = attached()
        var phases: [AgentPhase?] = []
        var reads: [ThreadActivity.Lookup] = []
        for (method, params) in try Fixture("subagent-spawn").notifications {
            reads += try activity.handle(method: method, params: params)
            if phases.last != activity.phase { phases.append(activity.phase) }
        }
        // Idle for the moment between the root turn end and the child going active (about 20 ms in the lab).
        #expect(phases == [.idle, .working, .idle, .waitingForBackgroundAgents(1), .idle])
        #expect(reads == [.parent(Self.child)], "the child turns active before its turn starts")
    }

    @Test func unknownActiveThreadCountsOnceReadAsChild() throws {
        var activity = attached()
        let (method, params) = try status(Self.child, "active")
        #expect(try activity.handle(method: method, params: params) == [.parent(Self.child)])
        #expect(try activity.handle(method: method, params: params).isEmpty, "looked up once")
        #expect(activity.phase == .idle)
        #expect(activity.parent(Self.root, of: Self.child).isEmpty, "the notified status counts")
        #expect(activity.phase == .waitingForBackgroundAgents(1))
        let grandchild = "g1"
        let (grandMethod, grandParams) = try status(grandchild, "active")
        #expect(try activity.handle(method: grandMethod, params: grandParams) == [.parent(grandchild)])
        _ = activity.parent(Self.child, of: grandchild)
        #expect(activity.phase == .waitingForBackgroundAgents(2))
        let (closedMethod, closedParams) = try status(Self.child, "notLoaded")
        _ = try activity.handle(method: closedMethod, params: closedParams)
        _ = try activity.handle(method: "thread/closed", params: try json(#"{"threadId":"g1"}"#))
        #expect(activity.phase == .idle)
    }

    /// A status notified while the lookup runs is newer than the status a read returns.
    @Test func statusNotifiedDuringTheLookupWins() throws {
        var activity = attached()
        let (method, params) = try status(Self.child, "active")
        _ = try activity.handle(method: method, params: params)
        let (idleMethod, idleParams) = try status(Self.child, "idle")
        _ = try activity.handle(method: idleMethod, params: idleParams)
        #expect(activity.parent(Self.root, of: Self.child).isEmpty)
        #expect(activity.phase == .idle)

        var loaded = attached()
        #expect(loaded.loaded([Self.child]) == [.parent(Self.child)])
        #expect(loaded.parent(Self.root, of: Self.child) == [.status(Self.child)])
        _ = try loaded.handle(method: method, params: params)
        loaded.readStatus(Self.child, WireThreadStatus(type: "idle"))
        #expect(loaded.phase == .waitingForBackgroundAgents(1))
    }

    @Test func threadsOfOtherRootsNeverCountAndAreReadOnce() throws {
        var activity = attached()
        let (method, params) = try status("other", "active")
        #expect(try activity.handle(method: method, params: params) == [.parent("other")])
        #expect(activity.parent("another-root", of: "other") == [.parent("another-root")], "an unknown parent is looked up")
        #expect(activity.parent(nil, of: "another-root").isEmpty)
        #expect(activity.phase == .idle)
        activity.reset()
        activity.rootStatus(WireThreadStatus(type: "idle"))
        #expect(try activity.handle(method: method, params: params).isEmpty)
        #expect(activity.loaded(["other", "another-root", Self.root, "new"]) == [.parent("new")])
        // A turn of another root never counts, even while running.
        _ = try activity.handle(method: "turn/started", params: try json(
            #"{"threadId":"other","turn":{"id":"t9","status":"inProgress","rootTurnId":"r9"}}"#
        ))
        #expect(activity.phase == .idle)
    }

    @Test func failedReadIsRequestedAgain() throws {
        var activity = attached()
        let (method, params) = try status(Self.child, "active")
        _ = try activity.handle(method: method, params: params)
        activity.lookupFailed(Self.child)
        #expect(try activity.handle(method: method, params: params) == [.parent(Self.child)])
    }

    /// Q13: Herdr reports `blocked` while an async question is pending and the root turn runs; the thread stays active.
    @Test func activeRootWorksWhateverItWaitsFor() throws {
        var activity = attached()
        let (method, params) = try status(Self.root, "active")
        _ = try activity.handle(method: method, params: params)
        #expect(activity.phase == .working)
        #expect(!activity.awaitsUser, "an async question sets no flag (Q13)")
        let (approval, approvalParams) = try status(Self.root, "active", flags: #"["waitingOnApproval"]"#)
        _ = try activity.handle(method: approval, params: approvalParams)
        #expect(activity.phase == .working)
        #expect(activity.awaitsUser)
        let (idle, idleParams) = try status(Self.root, "idle")
        _ = try activity.handle(method: idle, params: idleParams)
        #expect(!activity.awaitsUser)
    }

    @Test func subagentWaitingOnUserInputAwaitsUser() throws {
        var activity = attached()
        let (method, params) = try status(Self.child, "active", flags: #"["waitingOnUserInput"]"#)
        _ = try activity.handle(method: method, params: params)
        #expect(!activity.awaitsUser, "not a descendant before the lookup")
        _ = activity.parent(Self.root, of: Self.child)
        #expect(activity.awaitsUser)
        #expect(activity.phase == .waitingForBackgroundAgents(1))
        let (answered, answeredParams) = try status(Self.child, "active")
        _ = try activity.handle(method: answered, params: answeredParams)
        #expect(!activity.awaitsUser)
    }

    @Test func phaseIsUnknownBeforeAttachAndAfterReset() throws {
        var activity = ThreadActivity(rootThreadID: Self.root)
        #expect(activity.phase == nil)
        activity.rootStatus(nil)
        #expect(activity.phase == .idle)
        activity.reset()
        #expect(activity.phase == nil)
    }

    /// A child already running when the chat attaches: found among the loaded threads.
    @Test func loadedChildFoundAtAttach() throws {
        var activity = attached()
        #expect(activity.loaded([Self.root, Self.child]) == [.parent(Self.child)])
        #expect(activity.parent(Self.root, of: Self.child) == [.status(Self.child)])
        activity.readStatus(Self.child, WireThreadStatus(type: "active"))
        #expect(activity.phase == .waitingForBackgroundAgents(1))
        // Its turn, for a root turn from before the attach, ends it.
        _ = try activity.handle(method: "turn/started", params: try json(
            #"{"threadId":"\#(Self.child)","turn":{"id":"c1","status":"inProgress","rootTurnId":"r0"}}"#
        ))
        let (method, params) = try status(Self.child, "idle")
        _ = try activity.handle(method: method, params: params)
        #expect(activity.phase == .waitingForBackgroundAgents(1), "its turn still runs")
        _ = try activity.handle(method: "turn/completed", params: try json(
            #"{"threadId":"\#(Self.child)","turn":{"id":"c1","status":"completed","rootTurnId":"r0"}}"#
        ))
        #expect(activity.phase == .idle)
    }

    /// A grandchild whose lookup completes before the one of its parent waits for the parent (review probe).
    @Test func grandchildLookedUpBeforeItsParentWaits() throws {
        var activity = attached()
        let (grandMethod, grandParams) = try status("a-grand", "active")
        let (childMethod, childParams) = try status("b-child", "active")
        #expect(try activity.handle(method: grandMethod, params: grandParams) == [.parent("a-grand")])
        #expect(try activity.handle(method: childMethod, params: childParams) == [.parent("b-child")])
        #expect(activity.parent("b-child", of: "a-grand").isEmpty, "the parent lookup runs already")
        #expect(activity.parent(Self.root, of: "b-child").isEmpty)
        #expect(activity.phase == .waitingForBackgroundAgents(2))
    }

    /// A grandchild of an unknown parent: the parent is looked up, and its failure drops both for a later lookup.
    @Test func unknownParentIsLookedUpAndItsFailureDropsTheChild() throws {
        var activity = attached()
        #expect(activity.loaded(["g"]) == [.parent("g")])
        #expect(activity.parent("p", of: "g") == [.parent("p")])
        activity.lookupFailed("p")
        #expect(activity.loaded(["g", "p"]) == [.parent("g"), .parent("p")])
        #expect(activity.parent("p", of: "g").isEmpty)
        #expect(activity.parent(Self.root, of: "p") == [.status("p"), .status("g")])
    }

    /// A root `turn/completed` lost or undecodable: the idle root status ends the turn.
    @Test(arguments: ["idle", "systemError"]) func rootStatusOtherThanActiveEndsLostTurns(_ type: String) throws {
        var activity = attached()
        _ = try activity.handle(method: "turn/started", params: try json(
            #"{"threadId":"\#(Self.root)","turn":{"id":"t1","status":"inProgress","rootTurnId":"t1"}}"#
        ))
        let (active, activeParams) = try status(Self.root, "active")
        _ = try activity.handle(method: active, params: activeParams)
        #expect(activity.phase == .working)
        let (method, params) = try status(Self.root, type)
        _ = try activity.handle(method: method, params: params)
        #expect(activity.phase == .idle)
    }

    @Test func undecodableNotificationThrowsAndChangesNothing() throws {
        var activity = attached()
        #expect(throws: (any Error).self) {
            try activity.handle(method: "turn/started", params: try json(#"{"threadId":"\#(Self.root)","turn":{"id":1}}"#))
        }
        #expect(throws: (any Error).self) { try activity.handle(method: "thread/closed", params: try json("{}")) }
        #expect(activity.phase == .idle)
    }
}
