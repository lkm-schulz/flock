import FileStoreKit
import Foundation
import HerdrKit
import PerfKit

/// A `SessionStart` hook run of Claude Code in a Herdr pane, from `hooks/herdr-view-event.py` (`panes/<pane>.json`).
/// Claude Code runs the hook on start, `/clear`, `/resume`, compaction and fork; the session can be the one already shown.
public struct SessionStartReport: Sendable, Hashable {
    public var pane: PaneID
    public var session: ClaudeSessionID
    /// `HERDR_SOCKET_PATH` of the pane: the Herdr server that owns `pane`.
    public var socket: String?
    public var at: Date

    public init(pane: PaneID, session: ClaudeSessionID, socket: String? = nil, at: Date) {
        self.pane = pane
        self.session = session
        self.socket = socket
        self.at = at
    }
}

/// Session starts of Claude Code in Herdr panes.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `reports()` returns a new stream per call that yields the reports recorded after the call, batched per read, in
///   recording order; earlier reports are history the Herdr snapshot already covers.
/// - Only reports of the Herdr server the app talks to arrive.
/// - A missing report directory is not an error (the hook may not be installed); the stream stays silent.
/// - The stream never fails; it runs until the consumer cancels.
public protocol SessionStartSource: Sendable {
    func reports() -> AsyncStream<[SessionStartReport]>
}

/// Sessions that `SessionStart` hooks reported and the Herdr snapshot does not show yet.
///
/// Herdr records the session ID that its own `SessionStart` hook reports without sending an event (herdr 0.9.5), so
/// after `/clear`, `/resume` or a restart the snapshot keeps the old session until it is loaded again.
/// A report expects the snapshot to show its session in its pane; the expectation ends when the snapshot does, when the
/// pane is gone, or after `timeout` (Herdr never got the report, or a later session replaced it).
/// Pure value type; callers pass the clock.
public struct PaneSessionSync: Sendable, Hashable {
    /// Seconds a report waits for Herdr; Herdr took 50 to 70 ms after the hook in live checks.
    public static let defaultTimeout: TimeInterval = 5

    private struct Expectation: Sendable, Hashable {
        var session: ClaudeSessionID
        var deadline: Date
    }

    public var timeout: TimeInterval
    private var expected: [PaneID: Expectation] = [:]

    public init(timeout: TimeInterval = defaultTimeout) {
        self.timeout = timeout
    }

    /// Adds `reports`; a later report of the same pane replaces the earlier one.
    public mutating func expect(_ reports: [SessionStartReport], now: Date = Date()) {
        for report in reports {
            expected[report.pane] = Expectation(session: report.session, deadline: now.addingTimeInterval(timeout))
        }
    }

    /// Ends the expectations `snapshot` confirms or that are over; true while one remains, so the snapshot needs a
    /// reload.
    public mutating func needsRefresh(_ snapshot: SessionSnapshot, now: Date = Date()) -> Bool {
        expected = expected.filter { pane, expectation in
            guard now < expectation.deadline, snapshot.pane(pane) != nil else { return false }
            return snapshot.agent(in: pane)?.claudeSession != expectation.session
        }
        return !expected.isEmpty
    }
}

/// Reloads the Herdr snapshot of `store` after every session start that `source` reports, every `interval` until the
/// snapshot shows the reported session (`PaneSessionSync`). Runs until the calling task is cancelled.
@MainActor
public func followSessionStarts(
    _ source: any SessionStartSource, store: any HerdrSessionStore, interval: Duration = .milliseconds(100),
    sync: PaneSessionSync = PaneSessionSync()
) async {
    var sync = sync
    // Batches that arrive during a reload wait in the stream; the reloads cover their panes as well.
    for await reports in source.reports() {
        sync.expect(reports)
        while sync.needsRefresh(store.snapshot), !Task.isCancelled {
            await store.refresh()
            if !sync.needsRefresh(store.snapshot) { break }
            try? await Task.sleep(for: interval)
        }
    }
}

/// `SessionStartSource` polling `<bridge>/panes/<pane>.json`; each file holds the latest report of its pane as
/// `{"pane", "session", "socket", "ts"}`. Scans at most every `pollInterval` and between scans waits for a change of
/// the directory (`FileChangeSignal`), at most `idleInterval`.
public struct FilePaneSessionSource: SessionStartSource {
    public let directory: URL
    /// Socket path of the Herdr server whose panes count; nil accepts every report.
    public let socket: String?
    public let pollInterval: Duration
    public let idleInterval: Duration

    public init(
        directory: URL = BridgeDirectory.url.appending(path: "panes"), socket: String?,
        pollInterval: Duration = .milliseconds(250), idleInterval: Duration = .seconds(5)
    ) {
        self.directory = directory
        self.socket = socket.map(Self.normalized)
        self.pollInterval = pollInterval
        self.idleInterval = idleInterval
    }

    public func reports() -> AsyncStream<[SessionStartReport]> {
        let directory = directory, socket = socket, interval = pollInterval, idleInterval = idleInterval
        let start = Date()
        return AsyncStream { continuation in
            let task = Task {
                let signal = FileChangeSignal(url: directory)
                var seen: [String: Date] = [:]
                while !Task.isCancelled {
                    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                    var batch: [SessionStartReport] = []
                    for file in files where file.pathExtension == "json" {
                        guard let data = try? Data(contentsOf: file), let report = Self.decode(data),
                              report.at > max(start, seen[file.lastPathComponent] ?? start) else { continue }
                        seen[file.lastPathComponent] = report.at
                        if let socket, let other = report.socket, Self.normalized(other) != socket { continue }
                        batch.append(report)
                    }
                    Perf.event(batch.isEmpty ? "sessionStarts.poll.idle" : "sessionStarts.poll.work", .live, units: batch.count)
                    if !batch.isEmpty { continuation.yield(batch.sorted { $0.at < $1.at }) }
                    try? await Task.sleep(for: interval)
                    await signal.wait(upTo: idleInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Decodes a report file; nil for malformed content.
    public static func decode(_ data: Data) -> SessionStartReport? {
        guard let record = try? JSONValue.parse(data), let pane = record["pane"]?.stringValue,
              let session = record["session"]?.stringValue, let ts = record["ts"]?.doubleValue else { return nil }
        return SessionStartReport(
            pane: PaneID(rawValue: pane), session: ClaudeSessionID(rawValue: session), socket: record["socket"]?.stringValue,
            at: Date(timeIntervalSince1970: ts)
        )
    }

    private static func normalized(_ path: String) -> String {
        URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
