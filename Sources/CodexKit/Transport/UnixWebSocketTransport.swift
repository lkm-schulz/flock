import AgentKit
import Darwin
import Dispatch
import Foundation
import Synchronization

/// `CodexTransport` over the Unix socket of the app-server daemon of one `CODEX_HOME`, speaking WebSocket by hand.
/// Network.framework cannot run WebSocket over a Unix endpoint (`docs/design-rationale.md`).
public struct UnixWebSocketTransport: CodexTransport {
    /// Socket path; a symlink is resolved before connecting, because the daemon keeps the real socket under a short
    /// path to stay within the `sun_path` limit.
    public let socketPath: String
    public let handshakeTimeout: Duration

    public init(socketPath: String, handshakeTimeout: Duration = .seconds(5)) {
        self.socketPath = socketPath
        self.handshakeTimeout = handshakeTimeout
    }

    /// Transport for the daemon of `codexHome` (`$CODEX_HOME`, default `~/.codex`).
    public init(codexHome: URL) {
        self.init(socketPath: Self.socketURL(codexHome: codexHome).path)
    }

    /// Control socket of the daemon of `codexHome`.
    public static func socketURL(codexHome: URL) -> URL {
        codexHome.appending(path: "app-server-control/app-server-control.sock")
    }

    public func connect() async throws -> any CodexChannel {
        let path = socketPath
        let timeout = handshakeTimeout
        return try await Task.detached { try UnixWebSocketChannel.open(path: path, timeout: timeout) }.value
    }
}

final class UnixWebSocketChannel: CodexChannel {
    private let io: DispatchIO
    private let queue: DispatchQueue
    private let closed = Atomic<Bool>(false)
    private let leftover: Data
    private let streaming = Atomic<Bool>(false)
    /// Frames the socket buffer hasn't taken yet.
    private let unwritten = Atomic<Int>(0)

    private init(fd: Int32, leftover: Data) {
        queue = DispatchQueue(label: "codex.socket")
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        io.setLimit(lowWater: 1)
        self.leftover = leftover
    }

    /// Connects and upgrades synchronously; call off the cooperative pool.
    static func open(path: String, timeout: Duration) throws -> UnixWebSocketChannel {
        let resolved = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)).map { target in
            target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
        } ?? path
        guard FileManager.default.fileExists(atPath: resolved) else {
            throw CodexServerAbsent(reason: "no Codex app-server daemon socket at \(path)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard resolved.utf8.count < capacity else {
            throw AgentError.unavailable("socket path longer than \(capacity - 1) bytes: \(resolved)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: resolved.utf8)
            raw[resolved.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentError.unavailable("socket(): \(String(cString: strerror(errno)))") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let seconds = timeout.components.seconds
        var limit = timeval(tv_sec: Int(seconds), tv_usec: Int32(timeout.components.attoseconds / 1_000_000_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            let reason = String(cString: strerror(code))
            Darwin.close(fd)
            // A socket file left behind by a daemon that exited refuses connections.
            if code == ECONNREFUSED || code == ENOENT {
                throw CodexServerAbsent(reason: "no Codex app-server daemon listens at \(path): \(reason)")
            }
            throw AgentError.unavailable("cannot connect to the Codex app-server at \(path): \(reason)")
        }
        do {
            let leftover = try upgrade(fd)
            var none = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
            return UnixWebSocketChannel(fd: fd, leftover: leftover)
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func upgrade(_ fd: Int32) throws -> Data {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let request = WebSocketCodec.upgradeRequest(key: key)
        let written = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == request.count else {
            throw AgentError.unavailable("WebSocket upgrade write failed: \(String(cString: strerror(errno)))")
        }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            guard count > 0 else {
                let reason = count == 0 ? "connection closed" : String(cString: strerror(errno))
                throw AgentError.unavailable("WebSocket upgrade failed: \(reason)")
            }
            buffer.append(contentsOf: chunk[0..<count])
            do {
                if let rest = try WebSocketCodec.parseUpgradeResponse(buffer) { return rest }
            } catch {
                throw AgentError.unavailable("WebSocket upgrade failed: \(error)")
            }
        }
    }

    func messages() -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        guard !streaming.exchange(true, ordering: .relaxed) else {
            continuation.finish(throwing: AgentError.unavailable("channel already read"))
            return stream
        }
        // Accessed only on `queue`, where DispatchIO runs every handler.
        nonisolated(unsafe) var decoder = WebSocketCodec.FrameDecoder()
        nonisolated(unsafe) var assembler = WebSocketCodec.MessageAssembler()
        nonisolated(unsafe) var finished = false
        let handle: @Sendable (Data) -> Void = { [weak self] chunk in
            guard !finished else { return }
            do {
                for frame in try decoder.append(chunk) {
                    switch try assembler.accept(frame) {
                    case let .text(message): continuation.yield(message)
                    case let .ping(payload): self?.write(WebSocketCodec.encode(.pong, payload: payload, mask: Self.mask()))
                    case .close:
                        finished = true
                        continuation.finish()
                        self?.close()
                        return
                    case nil: break
                    }
                }
            } catch {
                finished = true
                continuation.finish(throwing: AgentError.unavailable("Codex app-server sent an invalid frame: \(error)"))
                self?.close()
            }
        }
        let leftover = leftover
        queue.async { if !leftover.isEmpty { handle(leftover) } }
        io.read(offset: 0, length: Int.max, queue: queue) { done, data, error in
            if let data, !data.isEmpty { handle(Data(data)) }
            guard done, !finished else { return }
            finished = true
            if error != 0, error != ECANCELED {
                continuation.finish(throwing: AgentError.unavailable("read from the Codex app-server: \(String(cString: strerror(error)))"))
            } else {
                continuation.finish()
            }
        }
        continuation.onTermination = { [weak self] _ in self?.close() }
        return stream
    }

    func send(_ message: Data) async throws {
        guard !closed.load(ordering: .relaxed) else { throw AgentError.unavailable("connection to the Codex app-server closed") }
        // Before encoding, which takes time for a large message: `flush` waits for a message from the call of `send` on.
        unwritten.add(1, ordering: .relaxed)
        let frame = WebSocketCodec.encode(.text, payload: message, mask: Self.mask())
        let data = frame.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Accessed only on `queue`.
            nonisolated(unsafe) var resumed = false
            io.write(offset: 0, data: data, queue: queue) { [weak self] done, _, error in
                if done { self?.unwritten.subtract(1, ordering: .relaxed) }
                guard !resumed else { return }
                if error != 0 {
                    resumed = true
                    continuation.resume(throwing: AgentError.unavailable("write to the Codex app-server: \(String(cString: strerror(error)))"))
                } else if done {
                    resumed = true
                    continuation.resume()
                }
            }
        }
    }

    func flush() async throws {
        while unwritten.load(ordering: .relaxed) > 0 { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func write(_ frame: Data) {
        guard !closed.load(ordering: .relaxed) else { return }
        unwritten.add(1, ordering: .relaxed)
        io.write(offset: 0, data: frame.withUnsafeBytes { DispatchData(bytes: $0) }, queue: queue) { [weak self] done, _, _ in
            if done { self?.unwritten.subtract(1, ordering: .relaxed) }
        }
    }

    func close() {
        guard !closed.exchange(true, ordering: .relaxed) else { return }
        io.close(flags: .stop)
    }

    deinit { close() }

    private static func mask() -> [UInt8] { (0..<4).map { _ in UInt8.random(in: 0...255) } }
}
