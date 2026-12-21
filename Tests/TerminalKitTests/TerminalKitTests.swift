import Darwin
import Foundation
import HerdrKit
import Synchronization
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

@Suite struct TerminalWireTests {
    @Test func decodesFullAndDeltaFramesAndClosed() throws {
        let full = Data(#"{"type":"terminal.frame","encoding":"ansi","full":true,"width":80,"height":24,"seq":3,"bytes":"aGk="}"#.utf8)
        #expect(try TerminalWire.decode(full) == .frame(TerminalFrame(sequence: 3, columns: 80, rows: 24, isFull: true, bytes: Data("hi".utf8))))
        let delta = Data(#"{"type":"terminal.frame","encoding":"ansi","full":false,"width":80,"height":24,"seq":4,"bytes":"bHM="}"#.utf8)
        #expect(try TerminalWire.decode(delta) == .frame(TerminalFrame(sequence: 4, columns: 80, rows: 24, isFull: false, bytes: Data("ls".utf8))))
        #expect(try TerminalWire.decode(Data(#"{"type":"terminal.closed","reason":"detached"}"#.utf8)) == .closed(reason: "detached"))
        #expect(try TerminalWire.decode(Data(#"{"type":"terminal.hello"}"#.utf8)) == .unknown(type: "terminal.hello"))
        #expect(throws: TerminalError.self) { try TerminalWire.decode(Data(#"{"type":"terminal.frame"}"#.utf8)) }
        #expect(throws: TerminalError.self) { try TerminalWire.decode(Data("not json".utf8)) }
    }

    @Test func encodesInputScrollAndResize() throws {
        #expect(try JSONValue.parse(TerminalWire.encode(.bytes(Data("hi".utf8)))) == ["type": "terminal.input", "bytes": "aGk="])
        #expect(try JSONValue.parse(TerminalWire.encode(.text("ls"))) == ["type": "terminal.input", "text": "ls"])
        #expect(try TerminalWire.encode(.text("ls")).last == UInt8(ascii: "\n"))
        let resize = try JSONValue.parse(TerminalWire.encodeResize(columns: 100, rows: 30))
        #expect(resize == ["type": "terminal.resize", "cols": 100, "rows": 30])
        #expect(throws: TerminalError.self) { try TerminalWire.encodeResize(columns: 0, rows: 30) }
    }

    /// Herdr turns each `terminal.scroll` into one wheel report or cursor key whatever its `lines`, so n lines must
    /// arrive as n messages.
    @Test func encodesScrollAsOneMessagePerLine() throws {
        let plain = try lines(TerminalWire.encode(.scroll(.up, lines: 3)))
        #expect(plain == Array(repeating: ["type": "terminal.scroll", "direction": "up", "lines": 1], count: 3))
        let positioned = try lines(TerminalWire.encode(.scroll(.down, lines: 1, at: TerminalCell(column: 4, row: 7))))
        #expect(positioned == [["type": "terminal.scroll", "direction": "down", "lines": 1, "column": 4, "row": 7]])
        #expect(throws: TerminalError.self) { try TerminalWire.encode(.scroll(.down, lines: 0)) }
        #expect(throws: TerminalError.self) {
            try TerminalWire.encode(.scroll(.down, lines: 1, at: TerminalCell(column: 70_000, row: 0)))
        }
    }

    @Test func encodesMouse() throws {
        let down = TerminalMouseEvent(.down, button: .left, at: TerminalCell(column: 2, row: 5), modifiers: [.control, .option])
        #expect(try lines(TerminalWire.encode(.mouse(down))) == [[
            "type": "terminal.mouse", "action": "down", "button": "left", "column": 2, "row": 5, "modifiers": 6,
        ]])
        let move = TerminalMouseEvent(.move, button: nil, at: TerminalCell(column: 0, row: 0))
        #expect(try lines(TerminalWire.encode(.mouse(move))) == [[
            "type": "terminal.mouse", "action": "move", "column": 0, "row": 0, "modifiers": 0,
        ]])
        #expect(throws: TerminalError.self) {
            try TerminalWire.encode(.mouse(TerminalMouseEvent(.up, button: .right, at: TerminalCell(column: -1, row: 0))))
        }
    }

    private func lines(_ data: Data) throws -> [JSONValue] {
        #expect(data.last == UInt8(ascii: "\n"))
        return try data.split(separator: UInt8(ascii: "\n")).map { try JSONValue.parse(Data($0)) }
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

/// `HerdrTerminalFeedFactory` against a fake `herdr` script that speaks the session wire format.
@Suite struct HerdrTerminalFeedTests {
    @Test func opensAtPaneSizeAndForwardsInput() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true)
        var frames = feed.frames.makeAsyncIterator()
        let first = try #require(try await frames.next())
        #expect(first.isFull && first.columns == 80 && first.rows == 24)
        #expect(herdr.startLine?.hasSuffix("control w1:p1 80 24") == true)
        #expect(feed.originalSize == TerminalSize(columns: 80, rows: 24))

        try await feed.send(.text("ls\r"))
        let echo = try #require(try await frames.next())
        #expect(!echo.isFull && echo.sequence == 2)
        #expect(try herdr.inputs().first == ["type": "terminal.input", "text": "ls\r"])
        await feed.close()
        #expect(try await frames.next() == nil)
        #expect(!herdr.isRunning)
    }

    @Test func closeRestoresSizeAfterExplicitResize() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true)
        try await feed.resize(columns: 100, rows: 30)
        try await feed.restoreSize()
        try await feed.resize(columns: 120, rows: 50)
        await feed.close()
        #expect(try herdr.inputs() == [
            ["type": "terminal.resize", "cols": 100, "rows": 30],
            ["type": "terminal.resize", "cols": 80, "rows": 24],
            ["type": "terminal.resize", "cols": 120, "rows": 50],
            ["type": "terminal.resize", "cols": 80, "rows": 24],
        ])
    }

    @Test func followsPaneSizeChangesUntilExplicitResize() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true)
        herdr.paneSize.set(TerminalSize(columns: 90, rows: 30))
        try await herdr.waitForInputs(count: 1)
        #expect(feed.originalSize == TerminalSize(columns: 90, rows: 30))
        try await feed.resize(columns: 50, rows: 10)
        herdr.paneSize.set(TerminalSize(columns: 50, rows: 10))
        try await Task.sleep(for: .milliseconds(100))
        await feed.close()
        #expect(try herdr.inputs() == [
            ["type": "terminal.resize", "cols": 90, "rows": 30],
            ["type": "terminal.resize", "cols": 50, "rows": 10],
            ["type": "terminal.resize", "cols": 90, "rows": 30],
        ])
    }

    @Test func closeRestoresSizeAfterOpeningAtExplicitSize() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true, size: TerminalSize(columns: 70, rows: 20))
        #expect(herdr.startLine?.hasSuffix("control w1:p1 70 20") == true)
        #expect(feed.originalSize == TerminalSize(columns: 80, rows: 24))
        await feed.close()
        #expect(try herdr.inputs() == [["type": "terminal.resize", "cols": 80, "rows": 24]])
    }

    /// A resize the feed cannot undo needs consent: without a known pane size, close could not restore the pane.
    @Test func explicitSizeNeedsKnownPaneSize() async throws {
        let herdr = try FakeHerdr()
        herdr.paneSize.set(nil)
        let size = TerminalSize(columns: 70, rows: 20)
        await #expect(throws: TerminalError.self) { try await herdr.factory().open(pane: "w1:p1", control: true) }
        await #expect(throws: TerminalError.self) { try await herdr.factory().open(pane: "w1:p1", control: true, size: size) }
        #expect(herdr.startLine == nil)
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true, size: size, allowsUnrestorableResize: true)
        #expect(herdr.startLine?.hasSuffix("control w1:p1 70 20") == true)
        #expect(feed.originalSize == nil)
        await #expect(throws: TerminalError.self) { try await feed.restoreSize() }
        await feed.close()
        let observer = try await herdr.factory().open(pane: "w1:p1", control: false, size: size)
        #expect(herdr.startLine?.hasSuffix("observe w1:p1 70 20") == true)
        await observer.close()
    }

    @Test func probeErrorReachesCaller() async throws {
        let herdr = try FakeHerdr()
        let factory = HerdrTerminalFeedFactory(binary: herdr.directory.appending(path: "herdr").path, sizeProbe: FailingProbe())
        await #expect(throws: HerdrError.transport("probe failed")) {
            try await factory.open(pane: "w1:p1", control: true, size: TerminalSize(columns: 70, rows: 20))
        }
        #expect(herdr.startLine == nil)
    }

    @Test func observerRejectsInputAndResize() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: false)
        #expect(herdr.startLine?.hasSuffix("observe w1:p1 80 24") == true)
        await #expect(throws: TerminalError.self) { try await feed.send(.text("x")) }
        await #expect(throws: TerminalError.self) { try await feed.resize(columns: 10, rows: 10) }
        await feed.close()
    }

    @Test func unknownPaneThrowsServerReason() async throws {
        let herdr = try FakeHerdr()
        await #expect(throws: HerdrError.server(code: "terminal_closed", message: "terminal target w9:p9 not found")) {
            try await herdr.factory().open(pane: "w9:p9", control: true)
        }
    }

    @Test func failedStartCarriesStderr() async throws {
        let herdr = try FakeHerdr()
        do {
            _ = try await herdr.factory().open(pane: "w8:p8", control: true)
            Issue.record("open succeeded")
        } catch let HerdrError.transport(reason) {
            #expect(reason.contains("exited 3") && reason.contains("boom"))
        }
    }

    @Test func paneClosingEndsFramesWithReason() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w1:p1", control: true)
        var frames = feed.frames.makeAsyncIterator()
        _ = try await frames.next()
        try await feed.send(.text("exit"))
        _ = try await frames.next()
        await #expect(throws: TerminalError.closed(reason: "pane closed")) { _ = try await frames.next() }
        await #expect(throws: TerminalError.self) { try await feed.send(.text("x")) }
        await feed.close()
    }

    @Test func closeKillsSessionIgnoringEndOfInput() async throws {
        let herdr = try FakeHerdr()
        let feed = try await herdr.factory().open(pane: "w7:p7", control: true)
        #expect(herdr.isRunning)
        await feed.close()
        #expect(!herdr.isRunning)
    }

    @Test func droppingFeedStopsSession() async throws {
        let herdr = try FakeHerdr()
        var feed: (any TerminalFeed)? = try await herdr.factory().open(pane: "w1:p1", control: true)
        #expect(feed != nil && herdr.isRunning)
        feed = nil
        for _ in 0..<100 where herdr.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!herdr.isRunning)
    }
}

/// Fake `herdr` binary in a temporary directory.
///
/// `terminal session <mode> <pane> --cols C --rows R` logs `<pid> <mode> <pane> C R`, prints a full frame, then logs
/// each stdin line and answers with a delta frame. Panes: `w9:p9` is unknown, `w8:p8` fails with stderr `boom` and exit
/// 3, `w7:p7` ignores stdin EOF. Input with text `exit` closes with reason `pane closed`.
private final class FakeHerdr: Sendable {
    let directory: URL
    let paneSize = SizeBox(TerminalSize(columns: 80, rows: 24))
    private var log: URL { directory.appending(path: "log") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "fake-herdr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "herdr")
        try Self.script(log: log.path).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func factory() -> HerdrTerminalFeedFactory {
        HerdrTerminalFeedFactory(
            binary: directory.appending(path: "herdr").path, sizeProbe: FixedProbe(box: paneSize),
            followInterval: .milliseconds(10)
        )
    }

    private var lines: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var startLine: String? { lines.first }

    func inputs() throws -> [JSONValue] {
        try lines.dropFirst().map { try JSONValue.parse(Data($0.utf8)) }
    }

    func waitForInputs(count: Int) async throws {
        for _ in 0..<200 where lines.count <= count { try await Task.sleep(for: .milliseconds(10)) }
    }

    var isRunning: Bool {
        guard let pid = startLine?.split(separator: " ").first.flatMap({ Int32($0) }) else { return false }
        return kill(pid, 0) == 0
    }

    private static func script(log: String) -> String {
        #"""
        #!/bin/bash
        LOG='\#(log)'
        [ "$1 $2" = "terminal session" ] || exit 64
        mode=$3 pane=$4 cols=$6 rows=$8
        frame() { printf '{"type":"terminal.frame","encoding":"ansi","full":%s,"width":%s,"height":%s,"seq":%s,"bytes":"aGk="}\n' "$1" "$cols" "$rows" "$2"; }
        case $pane in
          w9:p9) echo '{"type":"terminal.closed","reason":"terminal target w9:p9 not found"}'; exit 0 ;;
          w8:p8) echo boom >&2; exit 3 ;;
        esac
        echo "$$ $mode $pane $cols $rows" > "$LOG"
        frame true 1
        seq=1
        while IFS= read -r line; do
          echo "$line" >> "$LOG"
          seq=$((seq + 1))
          frame false $seq
          if [[ $line == *'"text":"exit"'* ]]; then
            echo '{"type":"terminal.closed","reason":"pane closed"}'; exit 0
          fi
        done
        if [ "$pane" = w7:p7 ]; then while :; do sleep 1; done; fi
        echo '{"type":"terminal.closed","reason":"detached"}'
        """#
    }
}

private final class SizeBox: Sendable {
    private let value: Mutex<TerminalSize?>
    init(_ size: TerminalSize?) { value = Mutex(size) }
    func set(_ size: TerminalSize?) { value.withLock { $0 = size } }
    func get() -> TerminalSize? { value.withLock { $0 } }
}

private struct FailingProbe: PaneSizeProbe {
    func reader(for pane: PaneID) async throws -> any PaneSizeReader { throw HerdrError.transport("probe failed") }
}

private struct FixedProbe: PaneSizeProbe, PaneSizeReader {
    let box: SizeBox
    func reader(for pane: PaneID) async throws -> any PaneSizeReader { self }
    func read() -> TerminalSize? { box.get() }
}
