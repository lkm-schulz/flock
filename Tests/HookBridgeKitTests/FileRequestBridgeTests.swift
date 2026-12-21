import Foundation
import HerdrKit
import HookBridgeKit
import Testing

struct FileRequestBridgeTests {
    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "bridge-\(UUID().uuidString)")
    }

    @Test func listsRequestsAndWritesResponseOnce() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requests = directory.appending(path: "requests")
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        try (["id": "r2", "created": 2, "agent": "x"] as JSONValue).data().write(to: requests.appending(path: "r2.json"))
        try (["id": "r1", "created": 1] as JSONValue).data().write(to: requests.appending(path: "r1.json"))
        try Data("{".utf8).write(to: requests.appending(path: "partial.json"))
        let bridge = FileRequestBridge(directory: directory)
        var iterator = bridge.requests().makeAsyncIterator()
        let pending = try #require(await iterator.next())
        #expect(pending.map(\.id) == ["r1", "r2"])
        #expect(pending[1].body["agent"] == "x")
        try bridge.respond(to: "r1", with: ["decision": "allow"])
        #expect(try JSONValue.parse(Data(contentsOf: directory.appending(path: "responses/r1.json"))) == ["decision": "allow"])
        #expect(try #require(await iterator.next()).map(\.id) == ["r2"])
        #expect(throws: BridgeError.requestGone(id: "r1")) { try bridge.respond(to: "r1", with: [:]) }
        #expect(throws: BridgeError.requestGone(id: "gone")) { try bridge.respond(to: "gone", with: [:]) }
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "alive").path))
    }

    @Test func dropsRequestOfDeadHook() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requests = directory.appending(path: "requests")
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let exited = try Process.run(URL(filePath: "/usr/bin/true"), arguments: [])
        exited.waitUntilExit()
        func request(_ id: String, pid: Int32) -> JSONValue {
            ["id": .string(id), "created": 1, "pid": .int(Int(pid))]
        }
        try request("dead", pid: exited.processIdentifier).data().write(to: requests.appending(path: "dead.json"))
        try request("live", pid: getpid()).data().write(to: requests.appending(path: "live.json"))
        var iterator = FileRequestBridge(directory: directory).requests().makeAsyncIterator()
        #expect(try #require(await iterator.next()).map(\.id) == ["live"])
        #expect(!FileManager.default.fileExists(atPath: requests.appending(path: "dead.json").path))
    }

    @Test func reportsUnwritableDirectory() async throws {
        let blocker = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: blocker) }
        try Data().write(to: blocker)
        let bridge = FileRequestBridge(directory: blocker.appending(path: "bridge"))
        var problems = bridge.problems().makeAsyncIterator()
        #expect(await problems.next() == .some(nil))
        let requests = bridge.requests()
        let consumer = Task { for await _ in requests {} }
        defer { consumer.cancel() }
        let problem = try #require(await problems.next() ?? nil)
        guard case let .io(path, _) = problem else { Issue.record("unexpected \(problem)"); return }
        #expect(path.hasPrefix(blocker.path))
    }
}
