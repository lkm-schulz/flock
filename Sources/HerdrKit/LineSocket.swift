import Dispatch
import Foundation
import Synchronization

/// Splits a byte stream into `\n`-terminated lines. Keeps an incomplete trailing line until more bytes arrive.
struct LineSplitter {
    private var buffer = Data()

    /// Appends `chunk` and returns every line completed by it, without the terminator. Empty lines are dropped.
    mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if !line.isEmpty { lines.append(Data(line)) }
        }
        return lines
    }

    /// Bytes received after the last terminator.
    var remainder: Data { buffer }
}

/// One Unix stream socket connection carrying newline-delimited messages.
///
/// Contract:
/// - `connect` opens the connection synchronously; failure throws `HerdrError.unavailable`.
/// - `send` writes one line (the terminator is appended) and returns once the bytes are handed to the kernel.
/// - `lines` may be called once; the stream yields each received line in order, finishes normally at end of file
///   (a trailing unterminated line is yielded first) and with `HerdrError.transport` on a read error.
///   Cancelling the consuming task closes the connection.
/// - `close` is idempotent and finishes `lines`.
final class LineSocket: Sendable {
    private let io: DispatchIO
    private let queue: DispatchQueue
    private let path: String
    private let closed = Atomic<Bool>(false)

    private init(fd: Int32, path: String) {
        self.path = path
        queue = DispatchQueue(label: "herdr.socket")
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        io.setLimit(lowWater: 1)
    }

    static func connect(path: String) throws -> LineSocket {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            throw HerdrError.unavailable("socket path longer than \(capacity - 1) bytes: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HerdrError.unavailable("socket(): \(String(cString: strerror(errno)))") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw HerdrError.unavailable("cannot connect to \(path): \(reason); is the Herdr server running?")
        }
        return LineSocket(fd: fd, path: path)
    }

    func send(_ line: Data) async throws {
        var payload = line
        payload.append(UInt8(ascii: "\n"))
        let data = payload.withUnsafeBytes { DispatchData(bytes: $0) }
        let path = path
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Accessed only on `queue`.
            nonisolated(unsafe) var resumed = false
            io.write(offset: 0, data: data, queue: queue) { done, _, error in
                guard !resumed else { return }
                if error != 0 {
                    resumed = true
                    continuation.resume(throwing: HerdrError.transport("write to \(path): \(String(cString: strerror(error)))"))
                } else if done {
                    resumed = true
                    continuation.resume()
                }
            }
        }
    }

    func lines() -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let path = path
        // Accessed only on `queue`, where DispatchIO runs every handler.
        nonisolated(unsafe) var splitter = LineSplitter()
        io.read(offset: 0, length: Int.max, queue: queue) { done, data, error in
            if let data, !data.isEmpty {
                for line in splitter.append(Data(data)) { continuation.yield(line) }
            }
            guard done else { return }
            if error != 0, error != ECANCELED {
                continuation.finish(throwing: HerdrError.transport("read from \(path): \(String(cString: strerror(error)))"))
            } else {
                if !splitter.remainder.isEmpty { continuation.yield(splitter.remainder) }
                continuation.finish()
            }
        }
        continuation.onTermination = { [weak self] _ in self?.close() }
        return stream
    }

    func close() {
        guard !closed.exchange(true, ordering: .relaxed) else { return }
        io.close(flags: .stop)
    }

    deinit { close() }
}
