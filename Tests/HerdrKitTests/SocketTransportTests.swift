import Foundation
@testable import HerdrKit
import Testing

@Suite struct LineSplitterTests {
    @Test func joinsChunksAndDropsEmptyLines() {
        var splitter = LineSplitter()
        #expect(splitter.append(Data(#"{"a":"#.utf8)).isEmpty)
        #expect(splitter.append(Data("1}\n\n{\"b\":2}\n{\"c\"".utf8)) == [Data(#"{"a":1}"#.utf8), Data(#"{"b":2}"#.utf8)])
        #expect(splitter.remainder == Data(#"{"c""#.utf8))
    }
}

@Suite struct SocketTransportTests {
    @Test func matchesReplyByID() async throws {
        let server = try FakeSocketServer { request, connection in
            // A line for another id must not complete the request.
            connection.send(["id": "other", "result": ["wrong": true]])
            connection.reply(to: request, ["method": request["method"] ?? .null, "params": request["params"] ?? .null])
        }
        let transport = HerdrSocketTransport(socketPath: server.path)
        let result = try await transport.request(method: "pane.focus", params: ["pane_id": "w1:p1"])
        #expect(result == ["method": "pane.focus", "params": ["pane_id": "w1:p1"]])
        #expect(server.requests.first?["id"]?.stringValue?.hasPrefix("hv:") == true)
    }

    @Test func concurrentRequestsGetTheirOwnReplies() async throws {
        let server = try FakeSocketServer { request, connection in
            connection.reply(to: request, request["params"]?["n"] ?? .null)
        }
        let transport = HerdrSocketTransport(socketPath: server.path)
        let results = try await withThrowingTaskGroup(of: (Int, JSONValue).self) { group in
            for n in 0..<20 {
                group.addTask { (n, try await transport.request(method: "echo", params: ["n": .int(n)])) }
            }
            return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        #expect(results.count == 20)
        #expect(results.allSatisfy { $0.value == .int($0.key) })
        #expect(Set(server.requests.compactMap { $0["id"]?.stringValue }).count == 20)
    }

    @Test func mapsErrorReply() async throws {
        let server = try FakeSocketServer { request, connection in
            connection.send(["id": request["id"] ?? .null, "error": ["code": "pane_not_found", "message": "no pane w9:p9"]])
        }
        let transport = HerdrSocketTransport(socketPath: server.path)
        await #expect(throws: HerdrError.server(code: "pane_not_found", message: "no pane w9:p9")) {
            try await transport.request(method: "pane.focus", params: ["pane_id": "w9:p9"])
        }
    }

    @Test func failsWhenServerClosesWithoutReply() async throws {
        let server = try FakeSocketServer { _, connection in connection.close() }
        let transport = HerdrSocketTransport(socketPath: server.path)
        await #expect(throws: HerdrError.transport("ping: connection closed without reply")) {
            try await transport.request(method: "ping", params: [:])
        }
    }

    @Test func timesOut() async throws {
        let server = try FakeSocketServer { _, _ in }
        let transport = HerdrSocketTransport(socketPath: server.path, requestTimeout: .milliseconds(100))
        await #expect(throws: HerdrError.self) { try await transport.request(method: "ping", params: [:]) }
    }

    @Test func reportsMissingServer() async {
        let transport = HerdrSocketTransport(socketPath: "/tmp/hv-missing-\(UUID().uuidString.prefix(8)).sock")
        await #expect {
            try await transport.request(method: "ping", params: [:])
        } throws: { error in
            if case .unavailable = error as? HerdrError { true } else { false }
        }
    }

    @Test func subscribeDeliversEventsThenFailsOnClose() async throws {
        let server = try FakeSocketServer { request, connection in
            connection.reply(to: request, ["type": "subscription_started"])
            connection.send(["event": "pane_focused", "data": ["pane_id": "w1:p1", "workspace_id": "w1"]])
            connection.send([
                "id": request["id"] ?? .null,
                "error": ["code": "events_lost", "message": "event subscription fell behind retained history"],
            ])
            connection.close()
        }
        let transport = HerdrSocketTransport(socketPath: server.path)
        let stream = try await transport.subscribe(HerdrSubscription.session(watching: [PaneID(rawValue: "w1:p1")]))
        var names: [String] = []
        await #expect(throws: HerdrError.transport("event stream closed by server")) {
            for try await event in stream { names.append(event.name) }
        }
        #expect(names == ["pane_focused", HerdrRawEvent.eventsLostName])
        let subscriptions = try #require(server.requests.first?["params"]?["subscriptions"])
        #expect(try subscriptions == JSONValue(encoding: HerdrSubscription.session(watching: [PaneID(rawValue: "w1:p1")])))
        #expect(server.requests.first?["method"] == "events.subscribe")
    }

    @Test func subscribeThrowsWhenRejected() async throws {
        let server = try FakeSocketServer { request, connection in
            connection.send(["id": request["id"] ?? .null, "error": ["code": "invalid_params", "message": "pane_id required"]])
        }
        let transport = HerdrSocketTransport(socketPath: server.path)
        await #expect(throws: HerdrError.server(code: "invalid_params", message: "pane_id required")) {
            _ = try await transport.subscribe([HerdrSubscription("pane.agent_status_changed")])
        }
    }
}
