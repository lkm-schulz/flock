import Foundation
import Synchronization

/// `HerdrTransport` on the Herdr API socket (newline-delimited JSON, API protocol 22).
///
/// Wire behavior (verified against herdr 0.9.5): the server answers one request per connection and then closes it;
/// a second request on the same connection gets no reply, and any line sent after `events.subscribe` ends the
/// subscription. Hence one short-lived connection per `request` and one long-lived connection per `subscribe` and `hold`.
/// Request IDs (`hv:<n>`) are still unique per transport and checked against the reply.
///
/// Socket path: `$HERDR_SOCKET_PATH` when set (Herdr exports it inside its panes and honours it in the CLI), else
/// `~/.config/herdr/herdr.sock` (default session). Named sessions use `~/.config/herdr/sessions/<name>/herdr.sock`.
public struct HerdrSocketTransport: HerdrTransport {
    public let socketPath: String
    /// Upper bound for one `request` round trip; exceeded → `HerdrError.transport`.
    public let requestTimeout: Duration

    private let ids: IDSource

    public init(socketPath: String = HerdrSocketTransport.defaultSocketPath, requestTimeout: Duration = .seconds(30)) {
        self.socketPath = socketPath
        self.requestTimeout = requestTimeout
        ids = IDSource()
    }

    public static var defaultSocketPath: String {
        if let path = ProcessInfo.processInfo.environment["HERDR_SOCKET_PATH"], !path.isEmpty { return path }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/herdr/herdr.sock").path
    }

    public func request(method: String, params: JSONValue) async throws -> JSONValue {
        let id = ids.next()
        let socket = try LineSocket.connect(path: socketPath)
        defer { socket.close() }
        let lines = socket.lines()
        try await socket.send(Self.encode(id: id, method: method, params: params))
        let timeout = requestTimeout
        return try await withThrowingTaskGroup(of: JSONValue.self) { group in
            group.addTask {
                for try await line in lines {
                    let message = try Self.parse(line, context: method)
                    // Only a reply to this request ends the wait; anything else on the connection is not ours.
                    guard message["id"]?.stringValue == id else { continue }
                    return try Self.result(of: message, method: method)
                }
                try Task.checkCancellation()
                throw HerdrError.transport("\(method): connection closed without reply")
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw HerdrError.transport("\(method): no reply within \(timeout)")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    public func subscribe(_ subscriptions: [HerdrSubscription]) async throws -> AsyncThrowingStream<HerdrRawEvent, Error> {
        let id = ids.next()
        let socket = try LineSocket.connect(path: socketPath)
        let lines = socket.lines()
        let (stream, continuation) = AsyncThrowingStream<HerdrRawEvent, Error>.makeStream()
        do {
            try await socket.send(
                Self.encode(id: id, method: "events.subscribe", params: JSONValue(encoding: ["subscriptions": subscriptions]))
            )
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, Error>) in
                    let pump = Task {
                        var confirmed = false
                        do {
                            for try await line in lines {
                                let message = try Self.parse(line, context: "event stream")
                                if confirmed {
                                    for event in try Self.events(in: message) { continuation.yield(event) }
                                } else {
                                    try Self.confirmSubscription(message, id: id)
                                    confirmed = true
                                    started.resume()
                                }
                            }
                            throw HerdrError.transport(
                                confirmed ? "event stream closed by server" : "events.subscribe: connection closed without reply"
                            )
                        } catch {
                            if confirmed { continuation.finish(throwing: error) } else { started.resume(throwing: error) }
                        }
                    }
                    continuation.onTermination = { _ in
                        pump.cancel()
                        socket.close()
                    }
                }
            } onCancel: {
                socket.close()
            }
        } catch {
            continuation.finish()
            socket.close()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return stream
    }

    /// Sends a request that the server answers and then holds as a lease on its connection (`notification.claim`),
    /// and returns once the server confirmed the request. The returned stream yields nothing: the stream finishes with
    /// an error when the server closes the connection, and terminating the stream (cancelling the consuming task)
    /// closes the connection, which ends the lease. An error reply throws `HerdrError.server`.
    public func hold(method: String, params: JSONValue) async throws -> AsyncThrowingStream<Never, Error> {
        let id = ids.next()
        let socket = try LineSocket.connect(path: socketPath)
        let lines = socket.lines()
        let (stream, continuation) = AsyncThrowingStream<Never, Error>.makeStream()
        do {
            try await socket.send(Self.encode(id: id, method: method, params: params))
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, Error>) in
                    let pump = Task {
                        var confirmed = false
                        do {
                            // The server sends nothing after the reply; the loop only waits for the connection to end.
                            for try await line in lines where !confirmed {
                                let message = try Self.parse(line, context: method)
                                guard message["id"]?.stringValue == id else { continue }
                                _ = try Self.result(of: message, method: method)
                                confirmed = true
                                started.resume()
                            }
                            throw HerdrError.transport(
                                confirmed ? "\(method): connection closed by server" : "\(method): connection closed without reply"
                            )
                        } catch {
                            if confirmed { continuation.finish(throwing: error) } else { started.resume(throwing: error) }
                        }
                    }
                    continuation.onTermination = { _ in
                        pump.cancel()
                        socket.close()
                    }
                }
            } onCancel: {
                socket.close()
            }
        } catch {
            continuation.finish()
            socket.close()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return stream
    }

    static func confirmSubscription(_ message: JSONValue, id: String) throws {
        guard message["id"]?.stringValue == id else {
            throw HerdrError.decoding("events.subscribe: reply for unknown id \(message["id"] ?? .null)")
        }
        let result = try result(of: message, method: "events.subscribe")
        guard result["type"]?.stringValue == "subscription_started" else {
            throw HerdrError.decoding("events.subscribe: unexpected reply type \(result["type"] ?? .null)")
        }
    }

    // MARK: Wire format

    static func encode(id: String, method: String, params: JSONValue) throws -> Data {
        try JSONValue.object(["id": .string(id), "method": .string(method), "params": params]).data()
    }

    static func parse(_ line: Data, context: String) throws -> JSONValue {
        do { return try JSONValue.parse(line) } catch {
            throw HerdrError.decoding("\(context): invalid JSON line: \(String(decoding: line.prefix(200), as: UTF8.self))")
        }
    }

    /// `result` of a reply, or the server error it carries.
    static func result(of message: JSONValue, method: String) throws -> JSONValue {
        if let error = message["error"] {
            throw HerdrError.server(
                code: error["code"]?.stringValue ?? "error", message: error["message"]?.stringValue ?? "\(method) failed"
            )
        }
        guard let result = message["result"] else { throw HerdrError.decoding("\(method): reply without result") }
        return result
    }

    /// Events carried by one line of a subscription connection.
    /// `{"event","data"}` is an event; an `events_lost` error reply maps to the `events_lost` event (the server sends
    /// it when the subscriber fell behind); any other error ends the stream.
    static func events(in message: JSONValue) throws -> [HerdrRawEvent] {
        if let name = message["event"]?.stringValue {
            return [HerdrRawEvent(name: name, data: message["data"] ?? .null)]
        }
        if let error = message["error"] {
            let code = error["code"]?.stringValue ?? "error"
            if code == HerdrRawEvent.eventsLostName { return [HerdrRawEvent(name: code, data: error)] }
            throw HerdrError.server(code: code, message: error["message"]?.stringValue ?? "event stream failed")
        }
        throw HerdrError.decoding("event stream: line without event: \(message)")
    }
}

/// Request IDs unique within one transport value and its copies.
private final class IDSource: Sendable {
    private let counter = Atomic<Int>(0)

    func next() -> String {
        "hv:\(counter.add(1, ordering: .relaxed).newValue)"
    }
}
