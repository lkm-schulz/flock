import Foundation
import os

/// `PerfRecorder` on `OSSignposter` and `os.Logger`, one signposter and logger per `PerfCategory` under `subsystem`,
/// plus an optional `PerfAggregator` for reports readable without Instruments.
///
/// - Intervals and events are signposts: Instruments (os_signpost, Points of Interest via `xctrace`) shows them while it
///   records; otherwise each costs a disabled-signpost check.
/// - Each ended interval also logs its duration at debug level (`log stream --level debug`), which the system drops
///   unless something streams it.
/// - Hangs log at error level with the top contributors when aggregating, so `log show` finds them afterwards.
public final class SignpostPerfRecorder: PerfRecorder {
    public let subsystem: String
    public let aggregator: PerfAggregator?
    private let signposters: [OSSignposter]
    private let loggers: [Logger]

    public init(subsystem: String, aggregator: PerfAggregator?) {
        self.subsystem = subsystem
        self.aggregator = aggregator
        signposters = PerfCategory.allCases.map { OSSignposter(subsystem: subsystem, category: $0.name) }
        loggers = PerfCategory.allCases.map { Logger(subsystem: subsystem, category: $0.name) }
    }

    public func logger(_ category: PerfCategory) -> Logger { loggers[category.rawValue] }

    public func begin(_ name: StaticString, _ category: PerfCategory) -> PerfInterval {
        let signposter = signposters[category.rawValue]
        let id = signposter.makeSignpostID()
        _ = signposter.beginInterval(name, id: id)
        return PerfInterval(name: name, category: category, start: PerfClock.now(), token: id.rawValue)
    }

    public func end(_ interval: PerfInterval, units: Int) {
        let end = PerfClock.now()
        let signposter = signposters[interval.category.rawValue]
        let state = OSSignpostIntervalState.beginState(id: OSSignpostID(interval.token))
        signposter.endInterval(interval.name, state, "units=\(units)")
        let microseconds = (end &- min(interval.start, end)) / 1_000
        loggers[interval.category.rawValue].debug(
            "\(interval.name, privacy: .public) \(microseconds) us units=\(units)"
        )
        aggregator?.recordInterval(
            interval.name.description, interval.category, start: interval.start, end: end, units: units,
            onMain: pthread_main_np() != 0
        )
    }

    public func event(_ name: StaticString, _ category: PerfCategory, units: Int) {
        signposters[category.rawValue].emitEvent(name, "units=\(units)")
        aggregator?.recordEvent(name.description, category, at: PerfClock.now(), units: units, onMain: pthread_main_np() != 0)
    }

    public func hang(start: UInt64, end: UInt64) {
        let milliseconds = (end &- min(start, end)) / 1_000_000
        signposters[PerfCategory.hang.rawValue].emitEvent("hang", "\(milliseconds) ms")
        guard let aggregator else {
            loggers[PerfCategory.hang.rawValue].error("Main thread busy \(milliseconds) ms")
            return
        }
        let contributors = aggregator.recordHang(start: start, end: end)
        let top = contributors.isEmpty ? "no measured work"
            : contributors.map { "\($0.name) x\($0.count) \(String(format: "%.1f", $0.ms)) ms" }.joined(separator: ", ")
        loggers[PerfCategory.hang.rawValue].error("Main thread busy \(milliseconds) ms; \(top, privacy: .public)")
    }

    public func flush() {
        guard let aggregator else { return }
        do { try aggregator.write() } catch {
            loggers[PerfCategory.launch.rawValue].error("Performance report not written: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func reset() { aggregator?.reset() }
}
