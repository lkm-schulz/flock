import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Synchronization
import TestSupport
import Testing

/// `ProcessTable` over a fixed list of processes.
private struct FakeProcessTable: ProcessTable {
    var processes: [Int32: ProcessStart]
    func start(of pid: Int32) -> ProcessStart? { processes[pid] }
}

@Suite struct CodexDaemonTests {
    /// `daemon.pid` as `codex app-server daemon start` writes it (0.174.0).
    static let record = #"""
    {"pid":3962,"processStartTime":"Mon Dec  7 16:28:48 2026","processIdentity":{"bootId":"12B1FFB1-08D1-4892-9BB9-9EA39BF4A112","uniqueId":53442295,"startSeconds":1796657328,"startMicroseconds":613524},"executableIdentity":{"digest":[99,249],"path_digest":[59,112]}}
    """#
    static let start = ProcessStart(seconds: 1_796_657_328, microseconds: 613_524)

    private func home(record: String?) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-daemon-\(UUID().uuidString)")
        let file = CodexDaemonRecord.url(codexHome: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let record { try Data(record.utf8).write(to: file) }
        return home
    }

    @Test func parsesTheRecord() throws {
        let record = try CodexDaemonRecord.parse(Data(Self.record.utf8))
        #expect(record == CodexDaemonRecord(pid: 3962, start: Self.start))
        #expect(try CodexDaemonRecord.parse(Data(#"{"pid":7}"#.utf8)) == CodexDaemonRecord(pid: 7, start: nil))
        #expect(throws: DecodingError.self) { try CodexDaemonRecord.parse(Data("not json".utf8)) }
    }

    @Test(arguments: [
        // The recorded process runs: the daemon.
        ([3962: start], Int32(3962)),
        // The pid runs, but started at another time: a reused pid.
        ([3962: ProcessStart(seconds: 1_796_657_328, microseconds: 1)], nil),
        // The recorded process ended.
        ([:], nil),
    ] as [([Int32: ProcessStart], Int32?)])
    func runningPIDNeedsTheRecordedProcess(processes: [Int32: ProcessStart], expected: Int32?) throws {
        let home = try home(record: Self.record)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(CodexDaemon(codexHome: home, processes: FakeProcessTable(processes: processes)).runningPID() == expected)
    }

    @Test func runningPIDNeedsARecordWithIdentity() throws {
        let processes = FakeProcessTable(processes: [3962: Self.start])
        let missing = try home(record: nil)
        let bare = try home(record: #"{"pid":3962}"#)
        defer { for home in [missing, bare] { try? FileManager.default.removeItem(at: home) } }
        #expect(CodexDaemon(codexHome: missing, processes: processes).runningPID() == nil)
        #expect(CodexDaemon(codexHome: bare, processes: processes).runningPID() == nil)
    }

    @Test func runningProcessesListTheUpdaterFirst() throws {
        let home = try home(record: Self.record)
        defer { try? FileManager.default.removeItem(at: home) }
        let updater = ProcessStart(seconds: 1_796_657_330, microseconds: 7)
        try Data(#"{"pid":3970,"processIdentity":{"startSeconds":1796657330,"startMicroseconds":7}}"#.utf8)
            .write(to: CodexDaemonRecord.updaterURL(codexHome: home))
        func pids(_ processes: [Int32: ProcessStart]) -> [Int32] {
            CodexDaemon(codexHome: home, processes: FakeProcessTable(processes: processes)).runningProcesses().map(\.pid)
        }
        #expect(pids([3962: Self.start, 3970: updater]) == [3970, 3962])
        #expect(pids([3962: Self.start]) == [3962])
        #expect(pids([3970: updater]).isEmpty)
    }

    @Test func systemProcessTableKnowsThisProcess() {
        let table = SystemProcessTable()
        #expect(table.start(of: getpid()) != nil)
        #expect(table.start(of: 0) == nil)
        #expect(table.start(of: Int32.max) == nil)
    }

    @Test func restartRunsCodexForItsHome() async throws {
        let calls = Mutex<[([String], [String: String])]>([])
        let home = URL(filePath: "/lab/codex")
        let daemon = CodexDaemon(codexHome: home, processes: FakeProcessTable(processes: [:])) { arguments, environment in
            calls.withLock { $0.append((arguments, environment)) }
            return (0, #"{"status":"restarted"}"#)
        }
        try await daemon.restart()
        let call = try #require(calls.withLock { $0.first })
        #expect(call.0 == ["app-server", "daemon", "restart"])
        #expect(call.1 == ["CODEX_HOME": "/lab/codex"])
    }

    @Test func failedRestartNamesTheCodexError() async throws {
        // Output of `codex app-server daemon start` against an orphaned daemon (0.174.0), trimmed.
        let output = """
        {"timestampMs":1796657966222,"processPid":60101,"stage":"process_spawn","outcome":"succeeded"}
        Error: app server did not become ready on /lab/codex/app-server-control/app-server-control.sock

        Caused by:
            1: No such file or directory (os error 2)
        """
        let daemon = CodexDaemon(codexHome: URL(filePath: "/lab/codex"), processes: FakeProcessTable(processes: [:])) { _, _ in (1, output) }
        let error = await #expect(throws: AgentError.self) { try await daemon.restart() }
        #expect(error == .rejected(
            "codex app-server daemon restart exited with 1: app server did not become ready on /lab/codex/app-server-control/app-server-control.sock"
        ))
        #expect(CodexDaemon.errorLine("") == "no output")
    }
}

@Suite struct OrphanedDaemonTests {
    @Test func missingSocketWithRunningDaemonIsOrphaned() async {
        let pid = Mutex<Int32?>(42)
        let transport = FakeCodexTransport()
        transport.setNoServer("no Codex app-server daemon socket at /lab/sock")
        let client = CodexClient(
            transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20),
            orphanedDaemon: { pid.withLock { $0 } }, log: { _ in }
        )
        defer { client.stop() }
        client.start()
        #expect(await eventually { client.server == .orphaned(pid: 42) })
        pid.withLock { $0 = nil }
        #expect(await eventually { client.server == .absent })
    }
}
