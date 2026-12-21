import FileStoreKit
import Foundation
import HerdrKit
import PerfKit
import Synchronization

/// One request file a blocking agent hook wrote into a `FileRequestBridge` directory.
public struct BridgeRequest: Identifiable, Sendable, Hashable {
    public var id: String
    public var created: Date
    /// Process ID of the hook waiting for the answer; nil when the file names none.
    public var pid: Int32?
    /// The whole request file; its agent-specific fields are read by the integration.
    public var body: JSONValue

    public init(id: String, created: Date, pid: Int32? = nil, body: JSONValue) {
        self.id = id
        self.created = created
        self.pid = pid
        self.body = body
    }

    /// Decodes a request file `{id, created, pid?, ...}`; nil when `id` is missing.
    public init?(file json: JSONValue) {
        guard let id = json["id"]?.stringValue, !id.isEmpty else { return nil }
        self.id = id
        created = Date(timeIntervalSince1970: json["created"]?.doubleValue ?? Date().timeIntervalSince1970)
        pid = json["pid"]?.intValue.flatMap { Int32(exactly: $0) }
        body = json
    }
}

/// Failure of a `FileRequestBridge`.
public enum BridgeError: Error, Sendable, Hashable {
    /// A bridge file or directory cannot be read or written; `reason` names the cause.
    case io(path: String, reason: String)
    /// The request was already answered, or its hook exited.
    case requestGone(id: String)
}

/// File protocol between blocking agent hooks and the app, independent of the agent.
///
/// Directory layout:
/// - `alive`: heartbeat, touched every 2 s while a `requests()` stream is consumed. Hooks treat a heartbeat older than
///   a few seconds as "app not running" and fall back to the terminal.
/// - `requests/<id>.json`: written atomically by a hook, `{id, created, pid, ...}`; removed by the hook on exit.
/// - `responses/<id>.json`: the hook output, written by `respond(to:with:)`; read and removed by the hook.
///
/// Contract:
/// - Isolation: `Sendable`.
/// - `requests()` returns a new stream per call. Each element is the complete list of unanswered requests, sorted by
///   `created`; the first element is the current list. Elements repeat only on change.
/// - Scans `requests/` every 300 ms while requests are pending (their hook processes can die unnoticed); without
///   requests, waits for a change of the directory (`FileChangeSignal`) until the next heartbeat.
/// - A request whose `pid` names no running process (hook killed with SIGKILL) is deleted on the next scan; a response
///   whose request is gone (hook exited before reading it) is deleted too.
/// - `respond(to:with:)` writes the answer once. Throws `BridgeError.requestGone` when the request file is gone or
///   already answered, `io` when the answer cannot be written.
/// - `problems()` returns a new stream per call. The first element is the current problem, later elements each change;
///   nil means the bridge works. Problems are failures of directory creation, heartbeat and scan. `currentProblem` is
///   the same value, read once.
public struct FileRequestBridge: Sendable {
    public let directory: URL
    private let problem = ProblemState()

    public init(directory: URL) {
        self.directory = directory
    }

    public func problems() -> AsyncStream<BridgeError?> { problem.stream() }

    public var currentProblem: BridgeError? { problem.value }

    private var requestsDirectory: URL { directory.appending(path: "requests") }
    private var responsesDirectory: URL { directory.appending(path: "responses") }

    public func requests() -> AsyncStream<[BridgeRequest]> {
        let bridge = self
        return AsyncStream { continuation in
            let task = Task {
                let signal = FileChangeSignal(url: bridge.requestsDirectory)
                var last: [BridgeRequest]?
                var lastBeat = Date.distantPast
                var beatProblem: BridgeError?
                while !Task.isCancelled {
                    if Date().timeIntervalSince(lastBeat) > 2 {
                        beatProblem = bridge.heartbeat()
                        lastBeat = Date()
                    }
                    let current: [BridgeRequest]
                    do throws(BridgeError) {
                        current = try bridge.scan()
                        bridge.problem.set(beatProblem)
                    } catch {
                        current = []
                        bridge.problem.set(beatProblem ?? error)
                    }
                    Perf.event(current != last ? "hooks.poll.work" : "hooks.poll.idle", .live, units: current.count)
                    if current != last {
                        continuation.yield(current)
                        last = current
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                    if current.isEmpty {
                        await signal.wait(upTo: .seconds(max(0, 2 - Date().timeIntervalSince(lastBeat))))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func respond(to id: String, with output: JSONValue) throws(BridgeError) {
        let name = "\(id).json"
        let target = responsesDirectory.appending(path: name)
        guard FileManager.default.fileExists(atPath: requestsDirectory.appending(path: name).path),
              !FileManager.default.fileExists(atPath: target.path) else { throw .requestGone(id: id) }
        do {
            try output.data().write(to: target, options: .atomic)
        } catch {
            throw .io(path: target.path, reason: error.localizedDescription)
        }
    }

    /// Creates the bridge directories and touches `alive`; returns the failure instead of throwing, so a failed
    /// heartbeat still lets the scan run.
    private func heartbeat() -> BridgeError? {
        let fm = FileManager.default
        for url in [requestsDirectory, responsesDirectory] {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                return .io(path: url.path, reason: error.localizedDescription)
            }
        }
        let alive = directory.appending(path: "alive")
        do {
            try Data(Date().ISO8601Format().utf8).write(to: alive, options: .atomic)
            return nil
        } catch {
            return .io(path: alive.path, reason: error.localizedDescription)
        }
    }

    private func scan() throws(BridgeError) -> [BridgeRequest] {
        let fm = FileManager.default
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: requestsDirectory, includingPropertiesForKeys: nil)
        } catch {
            throw .io(path: requestsDirectory.path, reason: error.localizedDescription)
        }
        let answered = Set((try? fm.contentsOfDirectory(atPath: responsesDirectory.path)) ?? [])
        let open = Set(files.map(\.lastPathComponent))
        for name in answered where name.hasSuffix(".json") && !open.contains(name) {
            try? fm.removeItem(at: responsesDirectory.appending(path: name))
        }
        return files
            .filter { $0.pathExtension == "json" && !answered.contains($0.lastPathComponent) }
            .compactMap { file -> BridgeRequest? in
                // Vanishes between listing and reading when the hook exits; unparsable while never complete (hooks
                // write atomically), so both are skipped.
                guard let request = (try? Data(contentsOf: file)).flatMap({ try? JSONValue.parse($0) })
                    .flatMap(BridgeRequest.init(file:)) else { return nil }
                if let pid = request.pid, !Self.processExists(pid) {
                    try? fm.removeItem(at: file)
                    return nil
                }
                return request
            }
            .sorted { $0.created < $1.created }
    }

    private static func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

/// Current problem of a bridge and the streams observing it.
private final class ProblemState: Sendable {
    private let state = Mutex<(value: BridgeError?, observers: [UUID: AsyncStream<BridgeError?>.Continuation])>(
        (nil, [:])
    )

    var value: BridgeError? { state.withLock(\.value) }

    func set(_ value: BridgeError?) {
        let observers = state.withLock { state -> [AsyncStream<BridgeError?>.Continuation] in
            guard state.value != value else { return [] }
            state.value = value
            return Array(state.observers.values)
        }
        for observer in observers { observer.yield(value) }
    }

    func stream() -> AsyncStream<BridgeError?> {
        let (stream, continuation) = AsyncStream.makeStream(of: BridgeError?.self)
        let id = UUID()
        // Yield under the lock so a concurrent `set` cannot be delivered before the current value.
        state.withLock { state in
            continuation.yield(state.value)
            state.observers[id] = continuation
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.observers.removeValue(forKey: id) } }
        return stream
    }
}
