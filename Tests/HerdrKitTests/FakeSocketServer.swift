import Foundation
@testable import HerdrKit
import Synchronization

/// In-process Unix socket server speaking newline-delimited JSON, for `HerdrSocketTransport` tests.
/// `handler` runs on a per-connection thread for every received line.
final class FakeSocketServer: Sendable {
    let path: String
    private let listener: Int32
    private let received = Received()

    init(handler: @escaping @Sendable (JSONValue, FakeConnection) -> Void) throws {
        // Short path: sockaddr_un holds 104 bytes.
        path = "/tmp/hv-\(UUID().uuidString.prefix(8)).sock"
        unlink(path)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 64) == 0 else {
            throw HerdrError.unavailable("fake server: \(String(cString: strerror(errno)))")
        }
        Thread.detachNewThread { [listener, received] in
            while true {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { return }
                var noSigPipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                let connection = FakeConnection(fd: fd)
                Thread.detachNewThread {
                    var splitter = LineSplitter()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let count = recv(fd, &buffer, buffer.count, 0)
                        guard count > 0 else { break }
                        for line in splitter.append(Data(buffer[..<count])) {
                            guard let message = try? JSONValue.parse(line) else { continue }
                            received.lines.withLock { $0.append(message) }
                            handler(message, connection)
                        }
                    }
                    connection.close()
                    // Only this thread closes the descriptor, so no later `recv` can read a reused descriptor number.
                    Darwin.close(fd)
                }
            }
        }
    }

    /// Every line received so far, parsed.
    var requests: [JSONValue] { received.lines.withLock { $0 } }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(path)
    }

    deinit { stop() }
}

private final class Received: Sendable {
    let lines = Mutex<[JSONValue]>([])
}

final class FakeConnection: Sendable {
    private let fd: Int32
    private let closed = Atomic<Bool>(false)

    init(fd: Int32) { self.fd = fd }

    func send(_ line: String) {
        guard !closed.load(ordering: .relaxed) else { return }
        let bytes = Array((line + "\n").utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    func send(_ message: JSONValue) {
        send(String(decoding: try! message.data(), as: UTF8.self))
    }

    /// Sends `result` as the reply to `request`.
    func reply(to request: JSONValue, _ result: JSONValue) {
        send(["id": request["id"] ?? .null, "result": result])
    }

    /// Ends the connection; the reader thread releases the descriptor.
    func close() {
        guard !closed.exchange(true, ordering: .relaxed) else { return }
        shutdown(fd, SHUT_RDWR)
    }
}
