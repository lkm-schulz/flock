import Foundation
import HerdrKit
import TerminalKit
import Testing
import TestSupport

@Suite struct TerminalFeedTests {
    @Test func observerFeedRejectsInput() async throws {
        let feed = try await FakeTerminalFeedFactory().open(pane: "w1:p1", control: false)
        await #expect(throws: TerminalError.unsupported("input")) { try await feed.send(.text("ls")) }
    }

    @Test func controlFeedDeliversFramesAndInput() async throws {
        let feed = FakeTerminalFeed(pane: "w1:p1")
        let frame = TerminalFrame(sequence: 1, columns: 80, rows: 24, isFull: true, bytes: Data("hi".utf8))
        feed.push(frame)
        var iterator = feed.frames.makeAsyncIterator()
        #expect(try await iterator.next() == frame)
        try await feed.send(.text("ls"))
        try await feed.resize(columns: 100, rows: 30)
        try await feed.restoreSize()
        #expect(feed.inputs == [.text("ls")])
        #expect(feed.sizes == [TerminalSize(columns: 100, rows: 30), TerminalSize(columns: 80, rows: 24)])
        await feed.close()
        #expect(try await iterator.next() == nil)
        await #expect(throws: TerminalError.self) { try await feed.send(.text("x")) }
    }
}

@Suite struct PointerMappingTests {
    @Test func mapsPointToClampedCell() {
        let grid = TerminalSize(columns: 80, rows: 24)
        #expect(grid.cell(x: 15.9, yFromTop: 31, cellWidth: 8, cellHeight: 16) == TerminalCell(column: 1, row: 1))
        #expect(grid.cell(x: -3, yFromTop: -1, cellWidth: 8, cellHeight: 16) == TerminalCell(column: 0, row: 0))
        #expect(grid.cell(x: 10_000, yFromTop: 10_000, cellWidth: 8, cellHeight: 16) == TerminalCell(column: 79, row: 23))
        #expect(grid.cell(x: .nan, yFromTop: 20, cellWidth: 0, cellHeight: 16) == TerminalCell(column: 0, row: 1))
    }

    @Test func accumulatesNotchesAndTrackpadDeltas() {
        func steps(_ deltas: [Double], precise: Bool) -> [String] {
            var accumulator = ScrollAccumulator()
            return deltas.map { delta in
                accumulator.add(delta: delta, precise: precise, lineHeight: 16).map { "\($0.direction)\($0.lines)" } ?? "-"
            }
        }
        #expect(steps([3, -1, 0, .infinity], precise: false) == ["up3", "down1", "-", "-"])
        // 10 + 30 points is 2.5 lines; the half line is dropped on reversal, so 12 points down stays under one line.
        #expect(steps([10, 30, -12, -12], precise: true) == ["-", "up2", "-", "down1"])
    }
}
