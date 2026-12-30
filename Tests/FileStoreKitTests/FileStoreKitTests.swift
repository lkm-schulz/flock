import FileStoreKit
import Foundation
import Testing

private struct Sample: Codable, Sendable, Hashable {
    var items: [String]
}

@Suite struct JSONFileStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "filestore-\(UUID().uuidString)")
    private var url: URL { directory.appending(path: "value.json") }
    private let initial = Sample(items: [])

    private func store() -> JSONFileStore<Sample> {
        JSONFileStore(url: url, defaultValue: initial, pollInterval: .milliseconds(50))
    }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    @Test func defaultUntilSavedThenSavedValueOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = store()
        let states = States(store.states { $0 })
        #expect(await states.next() == FileStoreState(value: initial))
        let saved = Sample(items: ["a"])
        try await store.save(saved)
        #expect(await states.next() == FileStoreState(value: saved))
        // The poll sees the file `save` wrote; it must not repeat the value.
        #expect(await states.next(seconds: 0.5) == nil)
        #expect(try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url)) == saved)
    }

    @Test func externalEditsReloadAndUnreadableKeepsLast() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let states = States(store().states { $0 })
        #expect(await states.next() == FileStoreState(value: initial))
        try write(#"{"items":["b"]}"#)
        #expect(await states.next() == FileStoreState(value: Sample(items: ["b"])))
        try write(#"{"items":[3]}"#)
        let broken = await states.next()
        #expect(broken?.value == Sample(items: ["b"]))
        guard case let .unreadable(path, reason, backupPath) = broken?.error else {
            Issue.record("unreadable file not reported: \(String(describing: broken))")
            return
        }
        #expect(path == url.path)
        #expect(reason.hasPrefix("items.[0]: "))
        #expect(backupPath == url.path + ".bak")
    }

    @Test func unreadableBeforeAnyValueReportsDefault() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("{")
        let states = States(store().states { $0 })
        let first = await states.next()
        #expect(first?.value == initial)
        #expect(first?.error != nil)
    }

    @Test func saveMovesEachUnreadableFileToFreeBackup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = store()
        try write("one")
        try await store.save(initial)
        try write("two")
        try await store.save(initial)
        #expect(try Data(contentsOf: directory.appending(path: "value.json.bak")) == Data("one".utf8))
        #expect(try Data(contentsOf: directory.appending(path: "value.json.bak2")) == Data("two".utf8))
        #expect(try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url)) == initial)
    }

    @Test func saveFailureThrowsIO() async {
        let store = JSONFileStore(url: URL(filePath: "/dev/null/value.json"), defaultValue: initial)
        await #expect {
            try await store.save(initial)
        } throws: { error in
            if case .io(path: "/dev/null/value.json", _) = error as? FileStoreError { true } else { false }
        }
    }
}

/// Reads a stream element by element; `next` returns nil when no element arrives within the deadline.
/// Used by one test task at a time.
private final class States: @unchecked Sendable {
    private var iterator: AsyncStream<FileStoreState<Sample>>.Iterator

    init(_ stream: AsyncStream<FileStoreState<Sample>>) { iterator = stream.makeAsyncIterator() }

    func next(seconds: Double = 2) async -> FileStoreState<Sample>? {
        await withTaskGroup(of: FileStoreState<Sample>?.self) { group in
            group.addTask { await self.iterator.next() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}

@Suite struct FileChangeSignalTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "signal-\(UUID().uuidString)")
    private var url: URL { directory.appending(path: "nested/file.jsonl") }

    private func append(_ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let handle = try? FileHandle(forWritingTo: url) else { return try Data(text.utf8).write(to: url) }
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// Seconds `wait(upTo:)` took.
    private func timedWait(_ signal: FileChangeSignal, upTo timeout: Duration) async -> Double {
        let start = ContinuousClock.now
        await signal.wait(upTo: timeout)
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    @Test func timesOutWithoutChange() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try append("a\n")
        let signal = FileChangeSignal(url: url)
        #expect(await timedWait(signal, upTo: .milliseconds(200)) >= 0.19)
    }

    @Test func creationInMissingDirectoryAndAppendsWake() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let signal = FileChangeSignal(url: url)
        try append("a\n")
        #expect(await timedWait(signal, upTo: .seconds(10)) < 5)
        let appended = Task {
            try await Task.sleep(for: .milliseconds(100))
            try append("b\n")
        }
        #expect(await timedWait(signal, upTo: .seconds(10)) < 5)
        try await appended.value
    }

    @Test func changesBeforeWaitCoalesce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try append("a\n")
        let signal = FileChangeSignal(url: url)
        for line in ["b\n", "c\n", "d\n"] { try append(line) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await timedWait(signal, upTo: .seconds(10)) < 1)
        #expect(await timedWait(signal, upTo: .milliseconds(300)) >= 0.29)
    }

    @Test func directoryEntriesWake() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let signal = FileChangeSignal(url: directory)
        try Data("{}".utf8).write(to: directory.appending(path: "request.json"), options: .atomic)
        #expect(await timedWait(signal, upTo: .seconds(10)) < 5)
    }

    @Test func cancellationEndsWait() async throws {
        let signal = FileChangeSignal(url: url)
        let start = ContinuousClock.now
        let waiting = Task { await signal.wait(upTo: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(100))
        waiting.cancel()
        await waiting.value
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}

extension FileChangeSignalTests {
    /// Cancellation holds the lock of the waiting task while its handler runs, and resuming a continuation takes that
    /// lock; a resume under the lock of the signal deadlocks when both happen at once.
    @Test(.timeLimit(.minutes(1))) func cancellationDuringTimeoutEndsWait() async {
        let signal = FileChangeSignal(url: url)
        for round in 0 ..< 20000 {
            let waiting = Task { await signal.wait(upTo: .zero) }
            let deadline = ContinuousClock.now + .nanoseconds(round * 97 % 5000)
            while ContinuousClock.now < deadline {}
            waiting.cancel()
            await waiting.value
        }
    }

    @Test func otherEntriesOfWatchedDirectoryStaySilent() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let signal = FileChangeSignal(url: url)
        try Data("x".utf8).write(to: directory.appending(path: "alive"), options: .atomic)
        #expect(await timedWait(signal, upTo: .milliseconds(300)) >= 0.29)
    }
}
