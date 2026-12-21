import Foundation
@testable import PerfKit
import Testing

private let ms: UInt64 = 1_000_000

@Suite struct PerfStatsTests {
    private func report(_ stats: PerfStats, now: UInt64 = 10_000 * ms) -> PerfReport {
        stats.report(now: now, process: "Test", pid: 1, writtenAt: Date(timeIntervalSince1970: 0))
    }

    @Test func nearestRankPercentiles() {
        let sorted: [UInt64] = Array(1...100)
        #expect(PerfStats.percentile(0.5, of: sorted) == 50)
        #expect(PerfStats.percentile(0.95, of: sorted) == 95)
        #expect(PerfStats.percentile(1, of: sorted) == 100)
        #expect(PerfStats.percentile(0, of: sorted) == 1)
        #expect(PerfStats.percentile(0.5, of: [7]) == 7)
        #expect(PerfStats.percentile(0.95, of: [1, 2, 3]) == 3)
    }

    @Test func intervalStatisticsPerName() {
        var stats = PerfStats(origin: 0)
        for duration in [4, 1, 3, 2, 10] as [UInt64] {
            stats.recordInterval("parse", .transcript, start: 100 * ms, end: (100 + duration) * ms, units: 5)
        }
        stats.recordInterval("load", .herdr, start: 0, end: 50 * ms)
        let rows = report(stats).intervals
        #expect(rows.map(\.name) == ["load", "parse"])
        let parse = try! #require(rows.last)
        #expect(parse.category == "transcript")
        #expect(parse.count == 5)
        #expect(parse.totalMs == 20)
        #expect(parse.meanMs == 4)
        #expect(parse.p50Ms == 3)
        #expect(parse.p95Ms == 10)
        #expect(parse.maxMs == 10)
        #expect(parse.units == 25)
    }

    @Test func reservoirKeepsExactCountTotalAndMax() {
        var stats = PerfStats(origin: 0)
        let count = PerfStats.sampleLimit * 3
        for index in 0..<count {
            stats.recordInterval("body", .views, start: 0, end: UInt64(index % 10 + 1) * ms)
        }
        let row = try! #require(report(stats).intervals.first)
        #expect(row.count == count)
        #expect(row.maxMs == 10)
        #expect(row.totalMs == Double((0..<count).reduce(0) { $0 + $1 % 10 + 1 }))
        // Uniform 1...10 ms: the sampled median stays near 5 or 6.
        #expect((5...6).contains(row.p50Ms))
    }

    @Test func eventsCountAndSortByCount() {
        var stats = PerfStats(origin: 0)
        stats.recordEvent("cache.miss", .markdown, at: 0)
        for _ in 0..<3 { stats.recordEvent("cache.hit", .markdown, at: 0, units: 2) }
        let rows = report(stats).events
        #expect(rows.map(\.name) == ["cache.hit", "cache.miss"])
        #expect(rows[0].count == 3)
        #expect(rows[0].units == 6)
    }

    @Test func hangsBelowThresholdAreIgnored() {
        var stats = PerfStats(origin: 0)
        #expect(stats.recordHang(start: 0, end: 99 * ms).isEmpty)
        #expect(report(stats).hangs.count == 0)
    }

    @Test func hangContributorsAreMainThreadWorkInsideTheSlice() {
        var stats = PerfStats(origin: 1_000 * ms)
        stats.recordInterval("blocks", .chat, start: 1_100 * ms, end: 1_180 * ms, onMain: true)
        stats.recordInterval("blocks", .chat, start: 1_190 * ms, end: 1_200 * ms, onMain: true)
        // Starts before the slice: only its part inside counts.
        stats.recordInterval("apply", .transcript, start: 1_050 * ms, end: 1_120 * ms, onMain: true)
        stats.recordInterval("parse", .transcript, start: 1_100 * ms, end: 1_400 * ms, onMain: false)
        stats.recordInterval("old", .chat, start: 0, end: 10 * ms, onMain: true)
        stats.recordEvent("ChatView.body", .views, at: 1_150 * ms, onMain: true)
        stats.recordHang(start: 1_100 * ms, end: 1_400 * ms)
        stats.recordHang(start: 2_000 * ms, end: 2_120 * ms)

        let hangs = report(stats).hangs
        #expect(hangs.count == 2)
        #expect(hangs.severeCount == 1)
        #expect(hangs.totalMs == 420)
        #expect(hangs.worst.map(\.durationMs) == [300, 120])
        #expect(hangs.worst[0].atSeconds == 0.1)
        #expect(hangs.worst[0].contributors == [
            PerfReport.Contributor(name: "blocks", count: 2, ms: 90),
            PerfReport.Contributor(name: "apply", count: 1, ms: 20),
            PerfReport.Contributor(name: "ChatView.body", count: 1, ms: 0),
        ])
        #expect(hangs.worst[1].contributors.isEmpty)
    }

    @Test func worstHangsKeepTheLongest() {
        var stats = PerfStats(origin: 0)
        for index in 0..<(PerfStats.worstHangLimit + 5) {
            stats.recordHang(start: 0, end: UInt64(100 + index) * ms)
        }
        let hangs = report(stats).hangs
        #expect(hangs.count == PerfStats.worstHangLimit + 5)
        #expect(hangs.worst.count == PerfStats.worstHangLimit)
        #expect(hangs.worst.first?.durationMs == Double(100 + PerfStats.worstHangLimit + 4))
        #expect(hangs.worst.last?.durationMs == 105)
    }

    @Test func generationChangesWithEveryRecord() {
        var stats = PerfStats(origin: 0)
        let initial = stats.generation
        stats.recordEvent("tick", .live, at: 0)
        #expect(stats.generation != initial)
    }
}

@Suite struct PerfReportFileTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "perf-\(UUID().uuidString)")

    @Test func aggregatorWritesJSONAndTextThatRoundTrip() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let aggregator = PerfAggregator(directory: directory, origin: 0)
        aggregator.recordInterval("transcript.parse", .transcript, start: 0, end: 2 * ms, units: 40, onMain: false)
        aggregator.recordEvent("markdown.cache.hit", .markdown, at: 0, units: 0, onMain: true)
        try aggregator.write()

        let report = try PerfReport.decode(Data(contentsOf: aggregator.jsonURL))
        #expect(report.format == 1)
        #expect(report.intervals == [PerfReport.Interval(
            name: "transcript.parse", category: "transcript", count: 1, totalMs: 2, meanMs: 2, p50Ms: 2, p95Ms: 2,
            maxMs: 2, units: 40
        )])
        #expect(report.events == [PerfReport.Event(name: "markdown.cache.hit", category: "markdown", count: 1, units: 0)])

        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: aggregator.jsonURL)) as? [String: Any])
        #expect(Set(json.keys) == ["format", "process", "pid", "writtenAt", "recordingSeconds", "intervals", "events", "hangs"])

        let text = try String(contentsOf: aggregator.textURL, encoding: .utf8)
        #expect(text.contains("transcript.parse"))
        #expect(text.contains("markdown.cache.hit"))
        #expect(text.contains("Main-thread hangs: 0"))
    }

    @Test func writeIfChangedSkipsUnchangedAndResetClears() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let aggregator = PerfAggregator(directory: directory, origin: 0)
        aggregator.recordEvent("tick", .live, at: 0, units: 0, onMain: false)
        try aggregator.write(onlyIfChanged: true)
        try FileManager.default.removeItem(at: aggregator.jsonURL)
        try aggregator.write(onlyIfChanged: true)
        #expect(!FileManager.default.fileExists(atPath: aggregator.jsonURL.path))

        aggregator.reset()
        try aggregator.write()
        #expect(try PerfReport.decode(Data(contentsOf: aggregator.jsonURL)).events.isEmpty)
    }
}
