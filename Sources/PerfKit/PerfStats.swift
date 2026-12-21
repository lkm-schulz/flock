import Foundation

/// Aggregated measurements of one recording: per-name interval statistics, event counts and main-thread hangs.
///
/// Value type without side effects; `PerfAggregator` owns one behind a lock. Times are `PerfClock` nanoseconds.
/// Count, total, maximum and units of each name are exact; percentiles come from at most `sampleLimit` samples per
/// name, a uniform reservoir sample once a name has more.
public struct PerfStats: Sendable {
    public static let sampleLimit = 4096
    /// Main-thread intervals and events kept to attribute hangs.
    public static let mainHistoryLimit = 4096
    /// Hangs kept with their contributors, longest first.
    public static let worstHangLimit = 25
    /// Contributors listed per hang.
    public static let contributorLimit = 6
    /// Hang threshold of the report; shorter slices passed to `recordHang` are ignored.
    public static let hangThreshold: UInt64 = 100_000_000
    /// Second hang tier counted separately: Apple calls a main-thread stall above 250 ms a hang.
    public static let severeHangThreshold: UInt64 = 250_000_000

    struct Series {
        var category: PerfCategory
        var count = 0
        var total: UInt64 = 0
        var max: UInt64 = 0
        var units = 0
        var samples: [UInt64] = []
    }

    struct Counter {
        var category: PerfCategory
        var count = 0
        var units = 0
    }

    struct MainRecord {
        var name: String
        var start: UInt64
        var end: UInt64
    }

    struct Hang {
        var start: UInt64
        var duration: UInt64
        var contributors: [PerfReport.Contributor]
    }

    /// Start of the recording; report times are relative to it.
    public private(set) var origin: UInt64
    private var intervals: [String: Series] = [:]
    private var events: [String: Counter] = [:]
    private var mainHistory: [MainRecord] = []
    private var mainNext = 0
    private var hangCount = 0
    private var severeHangCount = 0
    private var hangTotal: UInt64 = 0
    private var worstHangs: [Hang] = []
    private var random: SplitMix64
    /// Changes with every recorded measurement; lets writers skip unchanged reports.
    public private(set) var generation = 0

    public init(origin: UInt64, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.origin = origin
        random = SplitMix64(state: seed)
    }

    public mutating func recordInterval(
        _ name: String, _ category: PerfCategory, start: UInt64, end: UInt64, units: Int = 0, onMain: Bool = false
    ) {
        let duration = end &- min(start, end)
        var series = intervals[name] ?? Series(category: category)
        series.count += 1
        series.total &+= duration
        series.max = max(series.max, duration)
        series.units += units
        if series.samples.count < Self.sampleLimit {
            series.samples.append(duration)
        } else {
            // Reservoir sampling (algorithm R): every sample so far stays in with equal probability.
            let slot = Int(random.next() % UInt64(series.count))
            if slot < Self.sampleLimit { series.samples[slot] = duration }
        }
        intervals[name] = series
        if onMain { remember(MainRecord(name: name, start: start, end: end)) }
        generation += 1
    }

    public mutating func recordEvent(_ name: String, _ category: PerfCategory, at time: UInt64, units: Int = 0, onMain: Bool = false) {
        var counter = events[name] ?? Counter(category: category)
        counter.count += 1
        counter.units += units
        events[name] = counter
        if onMain { remember(MainRecord(name: name, start: time, end: time)) }
        generation += 1
    }

    /// Records a main run-loop slice; slices below `hangThreshold` are ignored. Contributors are the main-thread
    /// intervals overlapping the slice (time inside the slice) and the main-thread events inside it; returns them, or
    /// nothing for an ignored slice.
    @discardableResult
    public mutating func recordHang(start: UInt64, end: UInt64) -> [PerfReport.Contributor] {
        let duration = end &- min(start, end)
        guard duration >= Self.hangThreshold else { return [] }
        hangCount += 1
        if duration >= Self.severeHangThreshold { severeHangCount += 1 }
        hangTotal &+= duration
        generation += 1
        let contributors = contributors(start: start, end: end)
        if worstHangs.count == Self.worstHangLimit, let shortest = worstHangs.last, shortest.duration >= duration {
            return contributors
        }
        worstHangs.append(Hang(start: start, duration: duration, contributors: contributors))
        worstHangs.sort { $0.duration > $1.duration }
        if worstHangs.count > Self.worstHangLimit { worstHangs.removeLast() }
        return contributors
    }

    func contributors(start: UInt64, end: UInt64) -> [PerfReport.Contributor] {
        var byName: [String: (count: Int, overlap: UInt64)] = [:]
        for record in mainHistory where record.end >= start && record.start <= end {
            let overlap = min(record.end, end) - max(record.start, start)
            let current = byName[record.name] ?? (0, 0)
            byName[record.name] = (current.count + 1, current.overlap + overlap)
        }
        return byName
            .sorted { ($0.value.overlap, $0.value.count, $1.key) > ($1.value.overlap, $1.value.count, $0.key) }
            .prefix(Self.contributorLimit)
            .map { PerfReport.Contributor(name: $0.key, count: $0.value.count, ms: Self.milliseconds($0.value.overlap)) }
    }

    private mutating func remember(_ record: MainRecord) {
        if mainHistory.count < Self.mainHistoryLimit {
            mainHistory.append(record)
        } else {
            mainHistory[mainNext] = record
            mainNext = (mainNext + 1) % Self.mainHistoryLimit
        }
    }

    /// Nearest-rank percentile (`q` in 0...1) of `sorted`, which must be ascending and non-empty.
    public static func percentile(_ q: Double, of sorted: [UInt64]) -> UInt64 {
        let rank = Int((q * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    static func milliseconds(_ nanoseconds: UInt64) -> Double {
        (Double(nanoseconds) / 1_000).rounded() / 1_000
    }

    /// Report of everything recorded since `origin`, at `now`. Intervals sort by total time, events by count, both
    /// descending.
    public func report(now: UInt64, process: String, pid: Int32, writtenAt: Date) -> PerfReport {
        let intervalRows = intervals.map { name, series in
            let sorted = series.samples.sorted()
            return PerfReport.Interval(
                name: name, category: series.category.name, count: series.count,
                totalMs: Self.milliseconds(series.total),
                meanMs: Self.milliseconds(series.total / UInt64(max(series.count, 1))),
                p50Ms: Self.milliseconds(Self.percentile(0.5, of: sorted)),
                p95Ms: Self.milliseconds(Self.percentile(0.95, of: sorted)),
                maxMs: Self.milliseconds(series.max), units: series.units
            )
        }
        .sorted { ($0.totalMs, $1.name) > ($1.totalMs, $0.name) }
        let eventRows = events.map { name, counter in
            PerfReport.Event(name: name, category: counter.category.name, count: counter.count, units: counter.units)
        }
        .sorted { ($0.count, $1.name) > ($1.count, $0.name) }
        let hangs = PerfReport.Hangs(
            thresholdMs: Self.milliseconds(Self.hangThreshold), count: hangCount, severeCount: severeHangCount,
            severeThresholdMs: Self.milliseconds(Self.severeHangThreshold), totalMs: Self.milliseconds(hangTotal),
            worst: worstHangs.map { hang in
                PerfReport.Hang(
                    atSeconds: (Double(hang.start &- min(origin, hang.start)) / 1e6).rounded() / 1e3,
                    durationMs: Self.milliseconds(hang.duration), contributors: hang.contributors
                )
            }
        )
        return PerfReport(
            process: process, pid: pid, writtenAt: writtenAt,
            recordingSeconds: (Double(now &- min(origin, now)) / 1e6).rounded() / 1e3,
            intervals: intervalRows, events: eventRows, hangs: hangs
        )
    }
}

/// Deterministic generator for reservoir sampling (SplitMix64).
struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// File format of a recording (`report.json`); times in milliseconds, rounded to microseconds.
public struct PerfReport: Codable, Sendable, Equatable {
    public struct Interval: Codable, Sendable, Equatable {
        public var name: String
        public var category: String
        public var count: Int
        public var totalMs: Double
        public var meanMs: Double
        public var p50Ms: Double
        public var p95Ms: Double
        public var maxMs: Double
        /// Sum of the caller-defined size of each interval (lines, bytes); 0 when the name records none.
        public var units: Int
    }

    public struct Event: Codable, Sendable, Equatable {
        public var name: String
        public var category: String
        public var count: Int
        public var units: Int
    }

    public struct Contributor: Codable, Sendable, Equatable {
        public var name: String
        /// Intervals or events of this name inside the hang.
        public var count: Int
        /// Interval time inside the hang; 0 for events.
        public var ms: Double
    }

    public struct Hang: Codable, Sendable, Equatable {
        /// Start, in seconds since the recording started.
        public var atSeconds: Double
        public var durationMs: Double
        public var contributors: [Contributor]
    }

    public struct Hangs: Codable, Sendable, Equatable {
        public var thresholdMs: Double
        public var count: Int
        public var severeCount: Int
        public var severeThresholdMs: Double
        public var totalMs: Double
        /// Longest hangs, longest first.
        public var worst: [Hang]
    }

    public var format = 1
    public var process: String
    public var pid: Int32
    public var writtenAt: Date
    /// Time since launch or the last reset.
    public var recordingSeconds: Double
    public var intervals: [Interval]
    public var events: [Event]
    public var hangs: Hangs

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> PerfReport {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PerfReport.self, from: data)
    }

    /// Plain-text tables of the report (`report.txt`), for reading in a terminal.
    public var text: String {
        func number(_ value: Double) -> String { String(format: "%.2f", value) }
        func row(_ cells: [String], _ widths: [Int]) -> String {
            zip(cells, widths).enumerated().map { index, pair in
                let (cell, width) = pair
                let padding = String(repeating: " ", count: max(0, width - cell.count))
                return index == 0 ? cell + padding : padding + cell
            }.joined(separator: "  ")
        }
        var lines = ["HerdrView performance report: \(process) pid \(pid), \(number(recordingSeconds)) s recorded"]
        lines.append("")
        lines.append("Intervals (ms)")
        let intervalWidths = [max(28, intervals.map(\.name.count).max() ?? 0), 8, 10, 8, 8, 8, 8, 10]
        lines.append(row(["name", "count", "total", "mean", "p50", "p95", "max", "units"], intervalWidths))
        for interval in intervals {
            lines.append(row([
                interval.name, String(interval.count), number(interval.totalMs), number(interval.meanMs),
                number(interval.p50Ms), number(interval.p95Ms), number(interval.maxMs), String(interval.units),
            ], intervalWidths))
        }
        lines.append("")
        lines.append("Events")
        let eventWidths = [max(28, events.map(\.name.count).max() ?? 0), 8, 10]
        lines.append(row(["name", "count", "units"], eventWidths))
        for event in events { lines.append(row([event.name, String(event.count), String(event.units)], eventWidths)) }
        lines.append("")
        lines.append(
            "Main-thread hangs: \(hangs.count) >= \(number(hangs.thresholdMs)) ms, \(hangs.severeCount) >= "
                + "\(number(hangs.severeThresholdMs)) ms, \(number(hangs.totalMs)) ms total"
        )
        for hang in hangs.worst {
            let top = hang.contributors.map { "\($0.name) x\($0.count) \(number($0.ms))" }.joined(separator: ", ")
            lines.append("  at \(number(hang.atSeconds)) s: \(number(hang.durationMs)) ms; \(top.isEmpty ? "no measured work" : top)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
