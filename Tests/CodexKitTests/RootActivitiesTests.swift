import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import TestSupport
import Synchronization
import Testing

@Suite struct RootActivitiesTests {
    static let root = "01a27995-8e1a-7530-ab2e-19919fdbcf2c"
    static let child = "01a27995-941e-7041-8b8d-6c7d5ae3fc81"

    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    private func thread(_ id: String, status: String = "idle", parent: String? = nil, source: String = "user") -> WireThread {
        WireThread(id: id, threadSource: source, status: WireThreadStatus(type: status), parentThreadId: parent)
    }

    private func status(_ thread: String, _ type: String, flags: String = "[]") throws -> JSONValue {
        try json(#"{"threadId":"\#(thread)","status":{"type":"\#(type)","activeFlags":\#(flags)}}"#)
    }

    @Test func listedRootsReportTheirPhaseAndChildrenAreClassified() throws {
        var activities = RootActivities()
        let child = thread(Self.child, status: "active", parent: Self.root, source: "subAgent")
        let lookups = activities.listed([thread(Self.root), child, thread("other", status: "notLoaded")], loaded: [Self.root, Self.child])
        #expect(lookups == [.parent(Self.child)], "only loaded roots count, the child is looked up")
        #expect(activities.activities == [Self.root: SessionActivity(phase: .idle)])
        #expect(activities.parent(Self.root, of: Self.child) == [.status(Self.child)])
        activities.readStatus(Self.child, WireThreadStatus(type: "active"))
        #expect(activities.activities[Self.root] == SessionActivity(phase: .waitingForBackgroundAgents(1)))
    }

    /// Q13: after the root turn, Herdr reports idle while the subagent works, and blocked during an async question.
    @Test func followsStatusNotificationsWithoutSubscription() throws {
        var activities = RootActivities()
        _ = activities.listed([thread(Self.root)], loaded: [Self.root])
        _ = try activities.handle(method: "thread/status/changed", params: status(Self.root, "active"))
        #expect(activities.activities[Self.root] == SessionActivity(phase: .working), "async question: active, no flag")
        _ = try activities.handle(method: "thread/status/changed", params: status(Self.root, "active", flags: #"["waitingOnApproval"]"#))
        #expect(activities.activities[Self.root] == SessionActivity(phase: .working, awaitsUser: true))
        #expect(try activities.handle(method: "thread/status/changed", params: status(Self.child, "active")) == [.parent(Self.child)])
        _ = try activities.handle(method: "thread/status/changed", params: status(Self.root, "idle"))
        #expect(activities.parent(Self.root, of: Self.child).isEmpty)
        #expect(activities.activities[Self.root] == SessionActivity(phase: .waitingForBackgroundAgents(1)))
        _ = try activities.handle(method: "thread/status/changed", params: status(Self.child, "idle"))
        #expect(activities.activities[Self.root] == SessionActivity(phase: .idle))
    }

    @Test func startedRootJoinsAndUnloadedRootLeaves() throws {
        var activities = RootActivities()
        _ = activities.listed([], loaded: [])
        let started = try json(#"{"thread":{"id":"\#(Self.root)","threadSource":"user","status":{"type":"idle"}}}"#)
        _ = try activities.handle(method: "thread/started", params: started)
        #expect(activities.activities[Self.root] == SessionActivity(phase: .idle))
        let child = try json(#"{"thread":{"id":"\#(Self.child)","threadSource":"user","parentThreadId":"\#(Self.root)","status":{"type":"active"}}}"#)
        _ = try activities.handle(method: "thread/started", params: child)
        #expect(activities.activities[Self.child] == nil, "a thread with parent is no root")
        _ = try activities.handle(method: "thread/status/changed", params: status(Self.root, "notLoaded"))
        #expect(activities.activities.isEmpty)
        _ = try activities.handle(method: "thread/started", params: started)
        _ = try activities.handle(method: "thread/closed", params: json(#"{"threadId":"\#(Self.root)"}"#))
        #expect(activities.activities.isEmpty)
    }

    @Test func lookupsAreSharedAcrossRootsAndResetForgetsAll() throws {
        var activities = RootActivities()
        _ = activities.listed([thread("r1"), thread("r2")], loaded: ["r1", "r2"])
        #expect(try activities.handle(method: "thread/status/changed", params: status(Self.child, "active")) == [.parent(Self.child)])
        _ = activities.parent("r2", of: Self.child)
        #expect(activities.activities == ["r1": SessionActivity(phase: .idle), "r2": SessionActivity(phase: .waitingForBackgroundAgents(1))])
        activities.reset()
        #expect(activities.activities.isEmpty)
    }
}

/// `CodexIntegration.activities()` over a fake daemon: no thread is resumed.
@Suite struct IntegrationActivitiesTests {
    static let root = RootActivitiesTests.root
    static let child = RootActivitiesTests.child

    final class Latest: Sendable {
        private let value = Mutex<[AgentSessionID: SessionActivity]?>(nil)
        func set(_ activities: [AgentSessionID: SessionActivity]) { value.withLock { $0 = activities } }
        var activities: [AgentSessionID: SessionActivity]? { value.withLock { $0 } }
    }

    @Test(.timeLimit(.minutes(1))) func reportsRootPhaseFromStatusNotifications() async throws {
        let root = Self.root, child = Self.child
        let unloaded = Mutex(false)
        let transport = FakeCodexTransport { method, params in
            switch method {
            case "thread/loaded/list":
                return .result(["data": unloaded.withLock { $0 } ? [] : [.string(root), .string(child)]])
            case "thread/read" where params["threadId"]?.stringValue == root:
                return .result(["thread": ["id": .string(root), "threadSource": "user", "status": ["type": "active"]]])
            case "thread/read":
                return .result(["thread": [
                    "id": .string(child), "threadSource": "subAgent", "parentThreadId": .string(root), "status": ["type": "active"],
                ]])
            default: return .result([:])
            }
        }
        let client = CodexClient(transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20))
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, herdr: nil)
        let latest = Latest()
        let follower = Task {
            for await activities in integration.activities() { latest.set(activities) }
        }
        defer { follower.cancel() }
        let id = AgentSessionID(kind: .codex, value: root)
        #expect(await eventually { latest.activities?[id] == SessionActivity(phase: .working) })
        transport.notify("thread/status/changed", ["threadId": .string(root), "status": ["type": "idle"]])
        #expect(await eventually { latest.activities?[id] == SessionActivity(phase: .waitingForBackgroundAgents(1)) })
        transport.notify("thread/status/changed", ["threadId": .string(child), "status": ["type": "idle"]])
        #expect(await eventually { latest.activities?[id] == SessionActivity(phase: .idle) })
        #expect(transport.requests("thread/resume").isEmpty)
        // After a reconnect the listing decides: the daemon no longer holds the thread.
        unloaded.withLock { $0 = true }
        transport.dropConnections()
        #expect(await eventually { latest.activities?[id] == nil })
    }
}
