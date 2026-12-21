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

/// `CodexDaemonControl` that reports a settable pid and records restarts.
private final class FakeDaemonControl: CodexDaemonControl {
    private let state: Mutex<(pid: Int32?, restarts: Int, failure: String?)>

    init(pid: Int32?, failure: String? = nil) { state = Mutex((pid, 0, failure)) }

    var restarts: Int { state.withLock { $0.restarts } }
    func setPID(_ pid: Int32?) { state.withLock { $0.pid = pid } }
    func runningPID() -> Int32? { state.withLock { $0.pid } }

    func restart() async throws {
        let failure = state.withLock { state in
            state.restarts += 1
            return state.failure
        }
        if let failure { throw AgentError.rejected(failure) }
    }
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
    private let pane = Agent(
        id: PaneID(rawValue: "w1:p1"), terminalID: TerminalID(rawValue: "t"), workspaceID: WorkspaceID(rawValue: "w1"),
        tabID: TabID(rawValue: "w1:t1"), agent: "codex"
    )

    /// A client whose transport finds no socket, with `control` as the orphan check.
    private func client(_ control: FakeDaemonControl) -> CodexClient {
        let transport = FakeCodexTransport()
        transport.setNoServer("no Codex app-server daemon socket at /lab/sock")
        return CodexClient(
            transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20),
            orphanedDaemon: control.runningPID, log: { _ in }
        )
    }

    @Test func missingSocketWithRunningDaemonIsOrphaned() async {
        let control = FakeDaemonControl(pid: 42)
        let client = client(control)
        defer { client.stop() }
        client.start()
        #expect(await eventually { client.server == .orphaned(pid: 42) })
        control.setPID(nil)
        #expect(await eventually { client.server == .absent })
        #expect(client.server.isAbsent)
    }

    @Test func orphanIsTheSessionProblemWithARestart() async throws {
        let control = FakeDaemonControl(pid: 42)
        let client = client(control)
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, daemon: control, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: "t1"), pane: pane.id)
        #expect(await eventually { integration.sessionProblem(of: pane)?.action != nil })
        let problem = try #require(integration.sessionProblem(of: pane))
        #expect(problem.message == CodexIntegration.orphanedReason(pid: 42))
        #expect(problem.action?.title == "Restart Codex Daemon")
        // Without a thread list the placement follows the rollout, as with no daemon at all.
        #expect(integration.placement(of: "t1") == .unrecorded)
        #expect(await integration.setup().actions.contains { $0.id == CodexIntegration.restartActionID })

        _ = try await problem.action?.perform()
        #expect(control.restarts == 1)
    }

    @Test func restartSkipsADaemonNoLongerOrphaned() async throws {
        let control = FakeDaemonControl(pid: 42)
        let client = client(control)
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, daemon: control, herdr: nil)
        client.start()
        #expect(await eventually { client.server == .orphaned(pid: 42) })
        // Another daemon took the place of pid 42 between the check and the click.
        control.setPID(43)
        try await integration.restartOrphanedDaemon(pid: 42, daemon: control)
        #expect(control.restarts == 0)
    }

    @Test func failedRestartCarriesItsReason() async throws {
        let control = FakeDaemonControl(pid: 42, failure: "codex app-server daemon restart exited with 1: boom")
        let client = client(control)
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, daemon: control, herdr: nil)
        client.start()
        #expect(await eventually { client.server == .orphaned(pid: 42) })
        let error = await #expect(throws: AgentError.self) { try await integration.restartOrphanedDaemon(pid: 42, daemon: control) }
        #expect(error?.localizedDescription == "Couldn't restart the Codex daemon: codex app-server daemon restart exited with 1: boom")
    }

    @Test func absentSocketWithoutDaemonKeepsTheResolverReason() async throws {
        let control = FakeDaemonControl(pid: nil)
        let client = client(control)
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, daemon: control, herdr: nil)
        client.start()
        #expect(await eventually { client.server == .absent })
        #expect(integration.sessionProblem(of: pane)?.action == nil)
    }
}
