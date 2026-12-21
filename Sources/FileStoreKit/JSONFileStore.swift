import Foundation
import Synchronization

/// Failure of a `JSONFileStore` operation.
public enum FileStoreError: Error, Sendable, Hashable {
    case io(path: String, reason: String)
    /// The file exists but cannot be read or decoded; `save` moves the file to `backupPath` first.
    case unreadable(path: String, reason: String, backupPath: String)
}

/// Value in effect plus the problem with the stored file, if any.
public struct FileStoreState<Value: Sendable & Hashable>: Sendable, Hashable {
    /// The stored value, or while `error` is set the last value read (the store default before any).
    public var value: Value
    public var error: FileStoreError?

    public init(value: Value, error: FileStoreError? = nil) {
        self.value = value
        self.error = error
    }
}

/// One Codable value persisted as a JSON file, with live reload.
///
/// Contract:
/// - `states(_:)` returns a new stream per call. The first element is the current state: the stored value, or
///   `defaultValue` when no file exists. Later elements follow `save` calls and external edits (noticed by a watch of the
///   file, `FileChangeSignal`, and by polling the modification date every `pollInterval` as fallback); consecutive elements differ. A file that cannot be read or decoded keeps
///   the last value the stream yielded and sets `error` (`FileStoreError.unreadable`). Never fails; runs until cancelled.
/// - `save` writes the value atomically; `update` derives it from the stored value first and returns after every live stream received it. An unreadable file moves to
///   its backup path (`<name>.bak`, or `<name>.bak2`, ... when taken) first, so no file is replaced without a copy.
///   Throws `FileStoreError.io`.
public final class JSONFileStore<Value: Codable & Sendable & Hashable>: Sendable {
    public let url: URL
    public let defaultValue: Value
    public let pollInterval: Duration
    private let subscribers: Subscribers<Value>

    public init(url: URL, defaultValue: Value, pollInterval: Duration = .seconds(5)) {
        self.url = url
        self.defaultValue = defaultValue
        self.pollInterval = pollInterval
        subscribers = Subscribers(fallback: defaultValue)
    }

    /// States mapped through `transform`, so wrapping stores publish their own state type.
    public func states<State: Sendable>(
        _ transform: @escaping @Sendable (FileStoreState<Value>) -> State
    ) -> AsyncStream<State> {
        let url = url, interval = pollInterval, fallback = defaultValue, subscribers = subscribers
        return AsyncStream { continuation in
            let id = subscribers.add { continuation.yield(transform($0)) }
            let task = Task {
                var lastModified: Date?
                let signal = FileChangeSignal(url: url)
                var first = true
                while !Task.isCancelled {
                    let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                    if first || modified != lastModified {
                        lastModified = modified
                        first = false
                        subscribers.yield(Self.load(url, fallback: fallback), to: id)
                    }
                    await signal.wait(upTo: interval)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                subscribers.remove(id)
            }
        }
    }

    public func save(_ value: Value) async throws(FileStoreError) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if case .failure(.unreadable) = Self.load(url, fallback: defaultValue) {
                try FileManager.default.moveItem(at: url, to: Self.freeBackupURL(for: url))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            throw .io(path: url.path, reason: error.localizedDescription)
        }
        subscribers.yield(.success(value))
    }

    /// Read-modify-write under the `save` rules: `transform` receives the stored value (`defaultValue` when no file
    /// exists, nil when the file cannot be read or decoded) and returns the value to save.
    public func update(_ transform: (Value?) -> Value) async throws(FileStoreError) {
        try await save(transform(try? Self.load(url, fallback: defaultValue).get()))
    }

    private static func load(_ url: URL, fallback: Value) -> Result<Value, FileStoreError> {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .success(fallback)
        } catch {
            return .failure(unreadable(url, error))
        }
        do {
            return .success(try JSONDecoder().decode(Value.self, from: data))
        } catch {
            return .failure(unreadable(url, error))
        }
    }

    private static func unreadable(_ url: URL, _ error: Error) -> FileStoreError {
        let reason = (error as? DecodingError).map(describe) ?? error.localizedDescription
        return .unreadable(path: url.path, reason: reason, backupPath: freeBackupURL(for: url).path)
    }

    /// `localizedDescription` of a `DecodingError` omits the cause ("The data couldn't be read ...").
    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case let .dataCorrupted(context), let .keyNotFound(_, context), let .typeMismatch(_, context),
             let .valueNotFound(_, context):
            let path = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
            let detail = (context.underlyingError as? NSError)?.userInfo[NSDebugDescriptionErrorKey] as? String
            return [path.isEmpty ? nil : path, context.debugDescription, detail].compactMap { $0 }.joined(separator: ": ")
        @unknown default:
            return error.localizedDescription
        }
    }

    private static func freeBackupURL(for url: URL) -> URL {
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent + ".bak"
        var candidate = directory.appending(path: name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appending(path: name + String(n))
            n += 1
        }
        return candidate
    }
}

/// Thread-safe set of stream sinks, each with the last state it yielded.
private final class Subscribers<Value: Sendable & Hashable>: Sendable {
    private struct Subscriber {
        var sink: @Sendable (FileStoreState<Value>) -> Void
        var last: FileStoreState<Value>?
    }

    private let fallback: Value
    private let state = Mutex<(next: Int, subscribers: [Int: Subscriber])>((0, [:]))

    init(fallback: Value) {
        self.fallback = fallback
    }

    func add(_ sink: @escaping @Sendable (FileStoreState<Value>) -> Void) -> Int {
        state.withLock { state in
            state.next += 1
            state.subscribers[state.next] = Subscriber(sink: sink)
            return state.next
        }
    }

    func remove(_ id: Int) {
        _ = state.withLock { $0.subscribers.removeValue(forKey: id) }
    }

    func yield(_ result: Result<Value, FileStoreError>) {
        state.withLock { state in
            for id in state.subscribers.keys { yield(result, to: &state.subscribers[id]) }
        }
    }

    func yield(_ result: Result<Value, FileStoreError>, to id: Int) {
        state.withLock { state in yield(result, to: &state.subscribers[id]) }
    }

    // Under the lock, so a save and a poll cannot interleave between compare and yield.
    private func yield(_ result: Result<Value, FileStoreError>, to subscriber: inout Subscriber?) {
        guard let current = subscriber else { return }
        let next = switch result {
        case let .success(value): FileStoreState(value: value)
        case let .failure(error): FileStoreState(value: current.last?.value ?? fallback, error: error)
        }
        guard current.last != next else { return }
        subscriber?.last = next
        current.sink(next)
    }
}
