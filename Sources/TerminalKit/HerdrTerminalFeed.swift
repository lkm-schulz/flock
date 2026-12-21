import Darwin
import Foundation
import HerdrKit
import PerfKit
import Synchronization

/// Terminal feeds over `herdr terminal session control|observe` subprocesses (wire format: `TerminalWire`).
///
/// Every session subprocess gets `--cols/--rows`, because Herdr sets the pane PTY to the size of a control session
/// (default 120x40 without flags). The factory measures the pane with `sizeProbe`: without an explicit size it opens at
/// exactly that size, so attaching never changes the pane; with one, the measured size is what `close()` restores.
public struct HerdrTerminalFeedFactory: TerminalFeedFactory {
    public let binary: String
    public let sizeProbe: any PaneSizeProbe
    /// How often a control feed polls the pane size to follow resizes by other clients.
    public let followInterval: Duration

    public init(binary: String, sizeProbe: (any PaneSizeProbe)? = nil, followInterval: Duration = .seconds(1)) {
        self.binary = binary
        self.sizeProbe = sizeProbe ?? TTYPaneSizeProbe(binary: binary)
        self.followInterval = followInterval
    }

    /// Factory for the `herdr` binary `HerdrExecutable.locate()` finds. When none exists, `open` throws
    /// `HerdrError.unavailable`.
    public init() {
        self.init(binary: (try? HerdrExecutable.locate()) ?? "herdr")
    }

    public func open(
        pane: PaneID, control: Bool, size: TerminalSize?, allowsUnrestorableResize: Bool
    ) async throws -> any TerminalFeed {
        var reader: (any PaneSizeReader)?
        var probeError: Error?
        do {
            reader = try await sizeProbe.reader(for: pane)
        } catch {
            probeError = error
        }
        let paneSize = reader?.read()
        // A control session at an explicit size resizes the pane; only the measured size lets close() undo that.
        let needsPaneSize = size == nil || (control && !allowsUnrestorableResize)
        guard let openSize = size ?? paneSize, paneSize != nil || !needsPaneSize else {
            throw probeError ?? TerminalError.unsupported("size of pane \(pane.rawValue) is unknown")
        }
        let args = ["terminal", "session", control ? "control" : "observe", pane.rawValue,
                    "--cols", String(openSize.columns), "--rows", String(openSize.rows)]
        let session = try await SessionProcess.start(binary: binary, args: args)
        return HerdrTerminalFeed(
            pane: pane, capabilities: control ? [.input, .resize] : [], session: session,
            paneSize: paneSize, openSize: openSize, explicit: size != nil && control,
            follow: control ? reader.map { ($0, followInterval) } : nil
        )
    }
}

/// One `herdr terminal session` feed. See `TerminalFeed` for the contract.
final class HerdrTerminalFeed: TerminalFeed {
    let pane: PaneID
    let capabilities: TerminalCapabilities
    var frames: AsyncThrowingStream<TerminalFrame, Error> { session.frames }
    var originalSize: TerminalSize? { sizes.value.withLock { $0.pane } }

    fileprivate struct Sizes {
        /// Size to restore; the PTY size at open, updated while following.
        var pane: TerminalSize?
        /// Size of the session subprocess, as last sent to Herdr.
        var session: TerminalSize
        /// True after `resize` until `restoreSize()`; the feed then neither follows nor restores implicitly.
        var explicit: Bool
        /// Set by `close()`; the follower, which may wake after cancellation, then sends nothing.
        var closed = false
    }

    private let session: SessionProcess
    private let sizes: SizeState
    private let follower: Task<Void, Never>?

    init(
        pane: PaneID, capabilities: TerminalCapabilities, session: SessionProcess, paneSize: TerminalSize?,
        openSize: TerminalSize, explicit: Bool, follow: (any PaneSizeReader, Duration)?
    ) {
        self.pane = pane
        self.capabilities = capabilities
        self.session = session
        let sizes = SizeState(Sizes(pane: paneSize, session: openSize, explicit: explicit))
        self.sizes = sizes
        follower = follow.map { reader, interval in
            Task { [session] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard let current = reader.read() else {
                        Perf.event("terminal.size.poll.idle", .terminal)
                        continue
                    }
                    // Resizing the session to the PTY size it already has keeps the pane unchanged (no SIGWINCH) and
                    // makes Herdr render frames for the new grid.
                    let resized = (try? sizes.value.withLock { sizes in
                        guard !sizes.closed, !sizes.explicit, current != sizes.session else { return false }
                        sizes.pane = current
                        sizes.session = current
                        try session.write(TerminalWire.encodeResize(columns: current.columns, rows: current.rows))
                        return true
                    }) ?? false
                    Perf.event(resized ? "terminal.size.poll.work" : "terminal.size.poll.idle", .terminal)
                }
            }
        }
    }

    deinit {
        follower?.cancel()
        session.terminate()
    }

    func send(_ input: TerminalInput) async throws {
        guard capabilities.contains(.input) else { throw TerminalError.unsupported("input on an observer feed") }
        try session.write(TerminalWire.encode(input))
    }

    func resize(columns: Int, rows: Int) async throws {
        guard capabilities.contains(.resize) else { throw TerminalError.unsupported("resize on an observer feed") }
        let line = try TerminalWire.encodeResize(columns: columns, rows: rows)
        try sizes.value.withLock { sizes in
            sizes.explicit = true
            sizes.session = TerminalSize(columns: columns, rows: rows)
            try session.write(line)
        }
    }

    func restoreSize() async throws {
        guard capabilities.contains(.resize) else { throw TerminalError.unsupported("resize on an observer feed") }
        try sizes.value.withLock { sizes in
            guard let pane = sizes.pane else { throw TerminalError.unsupported("pane size at open is unknown") }
            sizes.explicit = false
            sizes.session = pane
            try session.write(TerminalWire.encodeResize(columns: pane.columns, rows: pane.rows))
        }
    }

    func close() async {
        follower?.cancel()
        let restore: TerminalSize? = sizes.value.withLock { sizes in
            defer {
                sizes.explicit = false
                sizes.closed = true
            }
            return !sizes.closed && sizes.explicit && sizes.pane != sizes.session ? sizes.pane : nil
        }
        if let restore, let line = try? TerminalWire.encodeResize(columns: restore.columns, rows: restore.rows) {
            try? session.write(line)
        }
        await session.stop()
    }
}

private final class SizeState: Sendable {
    let value: Mutex<HerdrTerminalFeed.Sizes>
    init(_ sizes: HerdrTerminalFeed.Sizes) { value = Mutex(sizes) }
}

/// A running `herdr terminal session` subprocess: JSON lines in on stdin, decoded frames out.
///
/// Ends the subprocess on `stop()` (stdin EOF, which Herdr answers with `terminal.closed` and exit; then SIGTERM, then
/// SIGKILL) and on `terminate()`. Herdr also exits on stdin EOF when this process dies, so no session outlives the app.
final class SessionProcess: Sendable {
    let frames: AsyncThrowingStream<TerminalFrame, Error>
    private let continuation: AsyncThrowingStream<TerminalFrame, Error>.Continuation
    private let process: ProcessBox
    private let input: FileHandle
    private let state = Mutex(State())
    private let stderrTail = Mutex(Data())
    /// Signalled when stderr reached EOF, so the exit reason includes the complete stderr tail.
    private let stderrDone = DispatchSemaphore(value: 0)

    private struct State {
        var attached: CheckedContinuation<Void, Error>?
        var stopping = false
        var finished = false
    }

    private init(process: Process, input: FileHandle) {
        (frames, continuation) = AsyncThrowingStream.makeStream()
        self.process = ProcessBox(process)
        self.input = input
    }

    /// Starts the subprocess and returns after its first frame. Throws `HerdrError.server` when Herdr closes the
    /// session before attaching (unknown pane) and `HerdrError.unavailable` / `.transport` when it cannot run.
    static func start(binary: String, args: [String]) async throws -> SessionProcess {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        // A write after Herdr exited must fail with EPIPE instead of killing the app with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let session = SessionProcess(process: process, input: stdin.fileHandleForWriting)
        do { try process.run() } catch {
            throw HerdrError.unavailable("cannot start \(binary): \(error.localizedDescription)")
        }
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        Thread.detachNewThread { session.readErrors(stderr.fileHandleForReading) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (attached: CheckedContinuation<Void, Error>) in
                session.state.withLock { $0.attached = attached }
                Thread.detachNewThread { session.readFrames(stdout.fileHandleForReading) }
            }
        } onCancel: {
            session.terminate()
        }
        return session
    }

    /// Writes encoded lines. Throws `TerminalError.closed` after the session ended.
    func write(_ line: Data) throws {
        guard !state.withLock({ $0.stopping || $0.finished }) else {
            throw TerminalError.closed(reason: "terminal session ended")
        }
        do {
            try input.write(contentsOf: line)
        } catch {
            throw TerminalError.closed(reason: "terminal session input failed: \(error.localizedDescription)")
        }
    }

    /// Ends the session gracefully and returns after the subprocess exited.
    func stop() async {
        state.withLock { $0.stopping = true }
        try? input.close()
        for signal in [SIGTERM, SIGKILL] {
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            guard process.isRunning else { break }
            process.send(signal)
        }
        finish(nil)
    }

    /// Ends the session without waiting; used when the feed is dropped.
    func terminate() {
        state.withLock { $0.stopping = true }
        try? input.close()
        if process.isRunning { process.send(SIGTERM) }
        finish(nil)
    }

    private func readFrames(_ output: FileHandle) {
        var buffer = Data()
        while true {
            let chunk = output.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard !line.isEmpty else { continue }
                handle(line: Data(line))
            }
        }
        process.waitUntilExit()
        _ = stderrDone.wait(timeout: .now() + 1)
        let status = process.terminationStatus
        let detail = String(decoding: stderrTail.withLock { $0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = "herdr terminal session exited \(status)" + (detail.isEmpty ? "" : ": \(detail)")
        attach(.failure(HerdrError.transport(reason)))
        finish(TerminalError.closed(reason: reason))
    }

    private func handle(line: Data) {
        let message: TerminalWire.Message
        do { message = try TerminalWire.decode(line) } catch {
            attach(.failure(HerdrError.decoding("\(error.localizedDescription)")))
            finish(error)
            if process.isRunning { process.send(SIGTERM) }
            return
        }
        switch message {
        case let .frame(frame):
            attach(.success(()))
            continuation.yield(frame)
        case let .closed(reason):
            attach(.failure(HerdrError.server(code: "terminal_closed", message: reason)))
            finish(TerminalError.closed(reason: reason))
        case .unknown:
            break
        }
    }

    private func readErrors(_ handle: FileHandle) {
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty {
                stderrDone.signal()
                return
            }
            stderrTail.withLock { tail in
                tail.append(chunk)
                if tail.count > 2000 { tail = Data(tail.suffix(2000)) }
            }
        }
    }

    private func attach(_ result: Result<Void, Error>) {
        let waiter: CheckedContinuation<Void, Error>? = state.withLock { state in
            defer { state.attached = nil }
            return state.attached
        }
        waiter?.resume(with: result)
    }

    /// Finishes `frames` once; normally when stopping, else with `error`.
    private func finish(_ error: Error?) {
        let stopping: Bool? = state.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            return state.stopping
        }
        guard let stopping else { return }
        if stopping || error == nil {
            continuation.finish()
        } else {
            continuation.finish(throwing: error)
        }
    }
}

/// `Process` behind a lock: `Process` is not `Sendable`, and the session touches it from reader threads and tasks.
private final class ProcessBox: Sendable {
    private let process: Mutex<Process>

    init(_ process: Process) {
        self.process = Mutex(process)
    }

    var isRunning: Bool { process.withLock { $0.isRunning } }
    var terminationStatus: Int32 { process.withLock { $0.terminationStatus } }
    var processIdentifier: Int32 { process.withLock { $0.processIdentifier } }

    func send(_ signal: Int32) {
        let pid = processIdentifier
        if pid > 0 { kill(pid, signal) }
    }

    /// Blocks until exit without holding the lock.
    func waitUntilExit() {
        while isRunning { usleep(10_000) }
    }
}
