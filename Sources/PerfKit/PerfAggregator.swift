import Foundation
import Synchronization

/// Thread-safe `PerfStats` that writes its report to `report.json` and `report.txt` in `directory`.
///
/// Contract: record calls take one uncontended lock and never do I/O; `write()` encodes outside the lock and replaces
/// both files atomically, so a reader never sees a partial report. `startWriting(every:)` writes whenever something
/// was recorded since the last write, until the returned task is cancelled.
public final class PerfAggregator: Sendable {
    public let directory: URL
    public var jsonURL: URL { directory.appending(path: "report.json") }
    public var textURL: URL { directory.appending(path: "report.txt") }

    private struct State {
        var stats: PerfStats
        var writtenGeneration = -1
    }

    private let state: Mutex<State>

    public init(directory: URL, origin: UInt64 = PerfClock.now()) {
        self.directory = directory
        state = Mutex(State(stats: PerfStats(origin: origin)))
    }

    public func recordInterval(_ name: String, _ category: PerfCategory, start: UInt64, end: UInt64, units: Int, onMain: Bool) {
        state.withLock { $0.stats.recordInterval(name, category, start: start, end: end, units: units, onMain: onMain) }
    }

    public func recordEvent(_ name: String, _ category: PerfCategory, at time: UInt64, units: Int, onMain: Bool) {
        state.withLock { $0.stats.recordEvent(name, category, at: time, units: units, onMain: onMain) }
    }

    /// Records a hang; returns its contributors (`PerfStats.recordHang`).
    @discardableResult
    public func recordHang(start: UInt64, end: UInt64) -> [PerfReport.Contributor] {
        state.withLock { $0.stats.recordHang(start: start, end: end) }
    }

    /// Drops every measurement; the next report starts now.
    public func reset() {
        state.withLock { $0.stats = PerfStats(origin: PerfClock.now()) }
    }

    public func report() -> PerfReport {
        let stats = state.withLock { $0.stats }
        let process = ProcessInfo.processInfo
        return stats.report(now: PerfClock.now(), process: process.processName, pid: process.processIdentifier, writtenAt: Date())
    }

    /// Writes the current report; with `onlyIfChanged`, skips the write when nothing was recorded since the last one.
    public func write(onlyIfChanged: Bool = false) throws {
        let (stats, changed) = state.withLock { state in
            defer { state.writtenGeneration = state.stats.generation }
            return (state.stats, state.stats.generation != state.writtenGeneration)
        }
        guard changed || !onlyIfChanged else { return }
        let process = ProcessInfo.processInfo
        let report = stats.report(now: PerfClock.now(), process: process.processName, pid: process.processIdentifier, writtenAt: Date())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try report.json().write(to: jsonURL, options: .atomic)
        try Data(report.text.utf8).write(to: textURL, options: .atomic)
    }

    public func startWriting(every interval: Duration, onError: @escaping @Sendable (any Error) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                do { try write(onlyIfChanged: true) } catch { onError(error) }
            }
        }
    }
}
