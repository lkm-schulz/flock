import AgentKit
import CodexKit
import Foundation
import HerdrKit
import Synchronization

/// `CodexTransport` serving an in-memory app-server.
///
/// Contract:
/// - `initialize` succeeds on its own (`setInitializeResult`); every other client request goes to `handler`, whose reply is sent back at once.
///   A request the handler leaves unanswered (nil) stays open.
/// - `sent` records every message the client wrote, in order, `initialize` and `initialized` included.
/// - `push` writes a server message (notification or request) to every open channel.
/// - `failConnect` makes `connect()` throw `AgentError.unavailable` with that reason, `noServer` throws
///   `CodexServerAbsent`; `dropConnections` closes every open channel as the server would.
public final class FakeCodexTransport: CodexTransport {
    public enum Reply: Sendable {
        case result(JSONValue)
        case error(code: Int, message: String)
    }

    public typealias Handler = @Sendable (_ method: String, _ params: JSONValue) -> Reply?

    private struct State {
        var handler: Handler
        var sent: [JSONValue] = []
        var channels: [UUID: AsyncThrowingStream<Data, Error>.Continuation] = [:]
        var failConnect: String?
        var noServer: String?
        var connects = 0
        var initializeResult: JSONValue = [
            "userAgent": .string("codex_cli_rs/\(CodexClient.protocolVersion) (fake)"), "codexHome": "/fake",
            "platformFamily": "unix", "platformOs": "macos",
        ]
    }

    private let state: Mutex<State>

    public init(handler: @escaping Handler = { _, _ in .result([:]) }) {
        state = Mutex(State(handler: handler))
    }

    public var sent: [JSONValue] { state.withLock { $0.sent } }
    public var connects: Int { state.withLock { $0.connects } }

    /// Params of the client requests named `method`, in order.
    public func requests(_ method: String) -> [JSONValue] {
        sent.filter { $0["method"]?.stringValue == method && $0["id"] != nil }.compactMap { $0["params"] ?? [:] }
    }

    public func setHandler(_ handler: @escaping Handler) { state.withLock { $0.handler = handler } }
    public func setFailConnect(_ reason: String?) { state.withLock { $0.failConnect = reason } }
    public func setNoServer(_ reason: String?) { state.withLock { $0.noServer = reason } }
    /// Result of later `initialize` requests; the default names `CodexClient.protocolVersion` in its user agent.
    public func setInitializeResult(_ result: JSONValue) { state.withLock { $0.initializeResult = result } }

    public func push(_ message: JSONValue) {
        let data = (try? message.data()) ?? Data()
        for channel in state.withLock({ Array($0.channels.values) }) { channel.yield(data) }
    }

    public func notify(_ method: String, _ params: JSONValue) {
        push(["method": .string(method), "params": params])
    }

    public func dropConnections() {
        let channels = state.withLock { state in
            defer { state.channels = [:] }
            return Array(state.channels.values)
        }
        for channel in channels { channel.finish() }
    }

    public func connect() async throws -> any CodexChannel {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let id = UUID()
        try state.withLock { state in
            if let reason = state.noServer { throw CodexServerAbsent(reason: reason) }
            if let reason = state.failConnect { throw AgentError.unavailable(reason) }
            state.connects += 1
            state.channels[id] = continuation
        }
        return Channel(transport: self, id: id, stream: stream, continuation: continuation)
    }

    fileprivate func received(_ data: Data, on continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        guard let message = try? JSONValue.parse(data) else { return }
        let (handler, initializeResult) = state.withLock { state in
            state.sent.append(message)
            return (state.handler, state.initializeResult)
        }
        guard let id = message["id"], let method = message["method"]?.stringValue else { return }
        let reply: Reply? = method == "initialize" ? .result(initializeResult) : handler(method, message["params"] ?? [:])
        switch reply {
        case let .result(result)?:
            continuation.yield((try? JSONValue.object(["id": id, "result": result]).data()) ?? Data())
        case let .error(code, text)?:
            let error: JSONValue = ["code": .int(code), "message": .string(text)]
            continuation.yield((try? JSONValue.object(["id": id, "error": error]).data()) ?? Data())
        case nil:
            break
        }
    }

    fileprivate func closed(_ id: UUID) {
        let channel = state.withLock { $0.channels.removeValue(forKey: id) }
        channel?.finish()
    }

    private final class Channel: CodexChannel {
        let transport: FakeCodexTransport
        let id: UUID
        let stream: AsyncThrowingStream<Data, Error>
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let isClosed = Mutex(false)

        init(
            transport: FakeCodexTransport, id: UUID, stream: AsyncThrowingStream<Data, Error>,
            continuation: AsyncThrowingStream<Data, Error>.Continuation
        ) {
            self.transport = transport
            self.id = id
            self.stream = stream
            self.continuation = continuation
            continuation.onTermination = { [weak transport] _ in transport?.closed(id) }
        }

        func messages() -> AsyncThrowingStream<Data, Error> { stream }

        func send(_ message: Data) async throws {
            if isClosed.withLock({ $0 }) { throw AgentError.unavailable("channel closed") }
            transport.received(message, on: continuation)
        }

        func flush() async throws {}

        func close() {
            isClosed.withLock { $0 = true }
            transport.closed(id)
        }
    }
}
