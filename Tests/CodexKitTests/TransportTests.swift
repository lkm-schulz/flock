import AgentKit
@testable import CodexKit
import Darwin
import Foundation
import HerdrKit
import Synchronization
import TestSupport
import Testing

@Suite struct WebSocketCodecTests {
    private func roundTrip(_ count: Int) throws {
        let payload = Data((0..<count).map { UInt8($0 % 251) })
        let encoded = WebSocketCodec.encode(.text, payload: payload, mask: [1, 2, 3, 4])
        var decoder = WebSocketCodec.FrameDecoder()
        var frames: [WebSocketFrame] = []
        // Byte-sized chunks exercise every incomplete-header and incomplete-payload path.
        for chunk in stride(from: 0, to: encoded.count, by: 7) {
            frames += try decoder.append(encoded.subdata(in: chunk..<min(chunk + 7, encoded.count)))
        }
        #expect(frames == [WebSocketFrame(fin: true, opcode: .text, payload: payload)])
    }

    @Test func framesRoundTripAtEveryLengthEncoding() throws {
        for count in [0, 125, 126, 65535, 65536] { try roundTrip(count) }
    }

    @Test func fragmentsJoinAndControlFramesPassThrough() throws {
        var assembler = WebSocketCodec.MessageAssembler()
        #expect(try assembler.accept(WebSocketFrame(fin: false, opcode: .text, payload: Data("ab".utf8))) == nil)
        #expect(try assembler.accept(WebSocketFrame(fin: true, opcode: .ping, payload: Data("p".utf8))) == .ping(Data("p".utf8)))
        #expect(try assembler.accept(WebSocketFrame(fin: true, opcode: .continuation, payload: Data("c".utf8))) == .text(Data("abc".utf8)))
        #expect(try assembler.accept(WebSocketFrame(fin: true, opcode: .close, payload: Data())) == .close)
        #expect(throws: WebSocketCodec.ProtocolError.self) {
            try assembler.accept(WebSocketFrame(fin: true, opcode: .continuation, payload: Data()))
        }
    }

    @Test func upgradeResponseSplitsLeftoverAndRejectsOtherStatus() throws {
        #expect(try WebSocketCodec.parseUpgradeResponse(Data("HTTP/1.1 101 Switching".utf8)) == nil)
        let leftover = try WebSocketCodec.parseUpgradeResponse(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\nXY".utf8))
        #expect(leftover == Data("XY".utf8))
        #expect(throws: WebSocketCodec.ProtocolError.self) {
            try WebSocketCodec.parseUpgradeResponse(Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8))
        }
    }
}

@Suite struct UnixWebSocketChannelTests {
    /// A server that takes no input after the upgrade, like a suspended daemon, until `read`.
    private final class StalledServer: Sendable {
        let path = "/tmp/flock-\(UUID().uuidString.prefix(8)).sock"
        private let listener: Int32
        private let peer = Mutex<Int32>(-1)

        init() throws {
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            try #require(bound == 0 && listen(listener, 1) == 0)
            Thread.detachNewThread { [self] in
                let client = accept(listener, nil, nil)
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.read(client, &buffer, buffer.count)
                let reply = "HTTP/1.1 101 Switching Protocols\r\n\r\n"
                _ = Darwin.write(client, reply, reply.utf8.count)
                peer.withLock { $0 = client }
            }
        }

        /// Whether at least `count` bytes wait unread.
        func holds(_ count: Int) -> Bool {
            var buffer = [UInt8](repeating: 0, count: count)
            return recv(peer.withLock { $0 }, &buffer, count, MSG_PEEK | MSG_DONTWAIT) == count
        }

        func read() {
            let client = peer.withLock { $0 }
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                while Darwin.read(client, &buffer, buffer.count) > 0 {}
                Darwin.close(client)
            }
        }

        deinit {
            Darwin.close(listener)
            unlink(path)
        }
    }

    @Test func flushWaitsForAServerThatStoppedReading() async throws {
        let server = try StalledServer()
        let channel = try await UnixWebSocketTransport(socketPath: server.path).connect()
        defer { channel.close() }
        try await channel.send(Data("small".utf8))
        try await channel.flush()
        let large = Task { try await channel.send(Data(count: 1_000_000)) }
        // More than the small message: the large one is partly written.
        #expect(await eventually(timeout: .seconds(30)) { server.holds(100) })
        let flush = Task { try await channel.flush() }
        try await Task.sleep(for: .milliseconds(100))
        flush.cancel()
        await #expect(throws: CancellationError.self) { try await flush.value }
        server.read()
        try await large.value
        try await channel.flush()
    }
}

@Suite struct CodexClientTests {
    private func client(_ transport: FakeCodexTransport) -> CodexClient {
        CodexClient(transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20), log: { _ in })
    }

    @Test func handshakeThenRequestReturnsResult() async throws {
        let transport = FakeCodexTransport { method, _ in method == "thread/loaded/list" ? .result(["data": ["t1"]]) : nil }
        let client = client(transport)
        defer { client.stop() }
        let result = try await client.request("thread/loaded/list")
        #expect(result == ["data": ["t1"]])
        #expect(transport.sent.prefix(2).compactMap { $0["method"]?.stringValue } == ["initialize", "initialized"])
    }

    @Test func errorReplyThrowsServerError() async throws {
        let transport = FakeCodexTransport { _, _ in .error(code: -32600, message: "no rollout found for thread") }
        let client = client(transport)
        defer { client.stop() }
        await #expect(throws: CodexServerError(code: -32600, message: "no rollout found for thread")) {
            try await client.request("thread/resume")
        }
    }

    @Test func unrecordedRolloutErrorsAreRecognized() {
        #expect(CodexServerError(code: -32600, message: "no rollout found for thread id t").isMissingRollout)
        #expect(CodexServerError(code: -32603, message: """
        failed to read thread: thread-store internal error: failed to read session metadata /h/r.jsonl: rollout at /h/r.jsonl is empty
        """).isMissingRollout)
        // A thread the daemon started, before its first turn is recorded (verified live on 0.167.0).
        #expect(CodexServerError(code: -32600, message: "list_turns is not supported yet").isMissingRollout)
        #expect(!CodexServerError(code: -32600, message: "thread not found").isMissingRollout)
    }

    @Test func unavailableDaemonFailsWithReason() async throws {
        let transport = FakeCodexTransport()
        transport.setFailConnect("socket missing")
        let client = client(transport)
        defer { client.stop() }
        await #expect(throws: AgentError.unavailable("socket missing")) { try await client.request("thread/loaded/list") }
    }

    @Test func reconnectsAfterDropAndAnnouncesIt() async throws {
        let transport = FakeCodexTransport()
        let client = client(transport)
        defer { client.stop() }
        let events = client.events()
        client.start()
        var iterator = events.makeAsyncIterator()
        guard case .connected? = await iterator.next() else { Issue.record("no first connect"); return }
        transport.push(["id": 5, "method": "item/commandExecution/requestApproval", "params": ["threadId": "t"]])
        guard case let .request(id, _, _, connection)? = await iterator.next() else { Issue.record("no request"); return }
        transport.dropConnections()
        guard case .disconnected? = await iterator.next() else { Issue.record("no disconnect"); return }
        guard case .connected? = await iterator.next() else { Issue.record("no reconnect"); return }
        #expect(transport.connects == 2)
        await #expect(throws: AgentError.self) {
            try await client.respond(to: id, result: ["decision": "accept"], on: connection)
        }
        transport.notify("warning", ["threadId": "t", "message": "hi"])
        guard case let .notification(method, _)? = await iterator.next() else { Issue.record("no notification"); return }
        #expect(method == "warning")
    }

    @Test func unhandledServerRequestIsDeclined() async throws {
        let transport = FakeCodexTransport()
        let client = client(transport)
        defer { client.stop() }
        _ = try await client.request("thread/loaded/list")
        transport.push(["id": 5, "method": "item/tool/call", "params": [:]])
        let declined = await eventually { transport.sent.contains { $0["id"] == 5 && $0["error"]?["code"] == -32601 } }
        #expect(declined)
    }

    @Test func handledRequestWithoutThreadIsRejected() async throws {
        let transport = FakeCodexTransport()
        let client = client(transport)
        defer { client.stop() }
        _ = try await client.request("thread/loaded/list")
        transport.push(["id": 6, "method": "item/commandExecution/requestApproval", "params": ["turnId": "u"]])
        let rejected = await eventually { transport.sent.contains { $0["id"] == 6 && $0["error"]?["code"] == -32602 } }
        #expect(rejected)
    }

    @Test func handshakeSendsAppVersionAndReadsServerVersion() async throws {
        let transport = FakeCodexTransport()
        transport.setInitializeResult(["userAgent": "codex-tui/0.160.1 (Mac OS 27.2.1; arm64) herdr/0.9.5", "codexHome": "/h"])
        let client = CodexClient(transport: transport, clientVersion: "1.2.3", log: { _ in })
        defer { client.stop() }
        _ = try await client.request("thread/loaded/list")
        #expect(transport.requests("initialize").first?["clientInfo"]?["version"] == "1.2.3")
        #expect(client.serverVersion == "0.160.1")
        #expect(client.versionMismatch?.contains("0.160.1") == true)
        #expect(client.versionMismatch?.contains(CodexClient.protocolVersion) == true)
    }

    @Test func matchingServerVersionHasNoMismatch() async throws {
        let transport = FakeCodexTransport()
        transport.setInitializeResult(["userAgent": .string("codex_cli_rs/\(CodexClient.protocolVersion) (Mac OS)")])
        let client = client(transport)
        defer { client.stop() }
        _ = try await client.request("thread/loaded/list")
        #expect(client.versionMismatch == nil)
    }

    @Test(arguments: [
        ("codex-tui/0.167.0 (Mac OS 27.2.1; arm64) herdr/0.9.5 (herdr_view_probe; 0.0.1)", "0.167.0"),
        ("codex_cli_rs/0.168.0-alpha.2 (Linux)", "0.168.0-alpha.2"), ("fake", nil),
    ] as [(String, String?)])
    func serverVersionComesFromUserAgent(agent: String, version: String?) {
        #expect(CodexClient.version(userAgent: agent) == version)
    }

    /// A newer daemon of the same major version only adds optional fields and methods (0.167.0 to 0.174.0, compared
    /// schema by schema), so the auto-updater moving the daemon ahead of the CLI is no problem. A daemon before 0.177.4
    /// lacks fields and methods CodexKit uses.
    @Test(arguments: [
        ("0.177.4", CodexClient.Compatibility.compatible), ("0.178.0", .compatible), ("0.178.0-alpha.2", .compatible),
        ("0.174.0", .older), ("0.167.0", .older), ("1.0.0", .otherMajor), ("0.174", .unreadable), ("dev", .unreadable),
    ])
    func serverVersionCompatibility(_ version: String, _ expected: CodexClient.Compatibility) {
        #expect(CodexClient.compatibility(of: version) == expected)
    }
}
