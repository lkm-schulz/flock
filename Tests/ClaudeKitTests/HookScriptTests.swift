@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing

/// Runs the scripts in `hooks/` and `scripts/` against the Swift side of the file protocol.
@Suite struct HookScriptTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let hooks = root.appending(path: "hooks")

    let directory = FileManager.default.temporaryDirectory.appending(path: "hook-scripts-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Starts `executable arguments` with `HERDR_VIEW_DIR` set to `directory`, `variables` added, and `input` on stdin.
    func launch(
        _ executable: String, _ arguments: [String], input: JSONValue?, variables: [String: String] = [:]
    ) throws -> (Process, Pipe) {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HERDR_VIEW_DIR"] = directory.path
        environment.merge(variables) { $1 }
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input.data()) }
        try stdin.fileHandleForWriting.close()
        return (process, stdout)
    }

    func exit(_ process: Process) async {
        while process.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func permissionHook() throws -> Process {
        let input: JSONValue = [
            "session_id": "s1", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
            "tool_input": ["command": "ls"], "transcript_path": .string(directory.appending(path: "none.jsonl").path),
        ]
        return try launch("/usr/bin/env", ["python3", "-I", Self.hooks.appending(path: "herdr-view-hook.py").path], input: input).0
    }

    /// Next non-empty request list, within 5 s.
    func nextRequests(_ iterator: inout AsyncStream<[HookRequest]>.Iterator) async throws -> [HookRequest] {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let requests = await iterator.next(), !requests.isEmpty { return requests }
        }
        throw ClaudeError.requestGone(id: "timeout")
    }

    @Test func hookRequestCarriesPidAndReturnsResponse() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = FileHookBridge(directory: directory)
        var iterator = bridge.requests().makeAsyncIterator()
        _ = await iterator.next()
        let launched = try launch("/usr/bin/env", ["python3", "-I", Self.hooks.appending(path: "herdr-view-hook.py").path], input: [
            "session_id": "s1", "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "ls"],
        ])
        let request = try #require(try await nextRequests(&iterator).first)
        #expect(request.pid == launched.0.processIdentifier)
        try await bridge.respond(to: request, with: .allow)
        await exit(launched.0)
        let output = try JSONValue.parse(launched.1.fileHandleForReading.readToEnd() ?? Data())
        #expect(output["hookSpecificOutput"]?["decision"]?["behavior"] == "allow")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "requests").path).isEmpty)
    }

    @Test func hookRemovesRequestOnSigterm() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = FileHookBridge(directory: directory)
        var iterator = bridge.requests().makeAsyncIterator()
        _ = await iterator.next()
        let process = try permissionHook()
        _ = try await nextRequests(&iterator)
        process.terminate()
        await exit(process)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "requests").path).isEmpty)
        #expect(await iterator.next() == [])
    }

    @Test func streamHookAppendsDeltasTheSourceReads() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appending(path: "alive"))
        // An open message from before the call marks the end of the initial read, after which no delta is filtered.
        let stream = directory.appending(path: "stream")
        try FileManager.default.createDirectory(at: stream, withIntermediateDirectories: true)
        let warmup = #"{"message_id":"m0","index":0,"final":false,"delta":"…","ts":\#(Date().timeIntervalSince1970)}"#
        try Data((warmup + "\n").utf8).write(to: stream.appending(path: "s1.jsonl"))
        let source = FileLiveStreamSource(directory: stream, pollInterval: .milliseconds(20))
        var iterator = source.deltas(for: "s1").makeAsyncIterator()
        #expect(await iterator.next()?.map(\.messageID) == ["m0"])
        for (index, delta) in ["Hel", "lo"].enumerated() {
            let (process, _) = try launch("/usr/bin/env", ["python3", "-I", Self.hooks.appending(path: "herdr-view-stream.py").path], input: [
                "session_id": "s1", "message_id": "m1", "index": .int(index), "final": .bool(index == 1), "delta": .string(delta),
            ])
            await exit(process)
        }
        var received: [LiveDelta] = []
        while received.count < 2, let batch = await iterator.next() { received += batch }
        #expect(received.map(\.text) == ["Hel", "lo"])
        #expect(received.map(\.isFinal) == [false, true])
        #expect(received.allSatisfy { abs($0.timestamp?.timeIntervalSinceNow ?? .infinity) < 10 })
    }

    @Test func eventHookAppendsCompactionsTheSourceReadsAndPrintsNothing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = Self.hooks.appending(path: "herdr-view-event.py").path
        let input: JSONValue = ["session_id": "s1", "hook_event_name": "PreCompact", "trigger": "manual", "custom_instructions": .null]
        // Without a fresh heartbeat the hook writes nothing.
        let (idle, _) = try launch("/usr/bin/env", ["python3", "-I", script], input: input)
        await exit(idle)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "events").path))

        try Data().write(to: directory.appending(path: "alive"))
        // A subagent compaction carries the session_id of the main conversation and must not read as one of it.
        for subagent: JSONValue in [
            ["session_id": "s1", "hook_event_name": "PreCompact", "trigger": "auto", "agent_id": "a1"],
            ["session_id": "s1", "hook_event_name": "PreCompact", "trigger": "auto", "transcript_path": "/p/s1/subagents/agent-a1.jsonl"],
        ] {
            let (process, _) = try launch("/usr/bin/env", ["python3", "-I", script], input: subagent)
            await exit(process)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "events/s1.jsonl").path))
        let source = FileCompactionSource(directory: directory.appending(path: "events"), pollInterval: .milliseconds(20))
        var iterator = source.events(for: "s1").makeAsyncIterator()
        for event: JSONValue in [input, ["session_id": "s1", "hook_event_name": "PostCompact", "trigger": "manual", "compact_summary": "S"]] {
            let (process, stdout) = try launch("/usr/bin/env", ["python3", "-I", script], input: event)
            await exit(process)
            // PreCompact stdout becomes compaction instructions, so the hook must print nothing.
            #expect(try stdout.fileHandleForReading.readToEnd() ?? Data() == Data())
            #expect(process.terminationStatus == 0)
        }
        var received: [CompactionEvent] = []
        while received.count < 2, let batch = await iterator.next() { received += batch }
        guard case let .started(trigger, at) = received.first, case .finished(.manual, _) = received.last else {
            Issue.record("unexpected events \(received)"); return
        }
        #expect(trigger == .manual)
        #expect(abs(at.timeIntervalSinceNow) < 10)
    }

    @Test func eventHookReportsSessionStartOfHerdrPaneTheSourceReads() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = Self.hooks.appending(path: "herdr-view-event.py").path
        try Data().write(to: directory.appending(path: "alive"))
        let source = FilePaneSessionSource(
            directory: directory.appending(path: "panes"), socket: "/tmp/herdr-a.sock", pollInterval: .milliseconds(20)
        )
        var iterator = source.reports().makeAsyncIterator()
        func start(_ session: String, pane: String, socket: String, agent: String? = nil, job: String? = nil) async throws {
            var fields: [String: JSONValue] = ["session_id": .string(session), "hook_event_name": "SessionStart", "source": "clear"]
            if let agent { fields["agent_id"] = .string(agent) }
            let input = JSONValue.object(fields)
            let (process, stdout) = try launch(
                "/usr/bin/env", ["python3", "-I", script], input: input,
                variables: ["HERDR_PANE_ID": pane, "HERDR_SOCKET_PATH": socket, "CLAUDE_JOB_DIR": job ?? ""]
            )
            await exit(process)
            // SessionStart stdout becomes context of the conversation, so the hook must print nothing.
            #expect(try stdout.fileHandleForReading.readToEnd() ?? Data() == Data())
            #expect(process.terminationStatus == 0)
        }
        // Another Herdr server, a subagent and a background session (pane of the daemon) report nothing to this source.
        try await start("other", pane: "w1:p3", socket: "/tmp/herdr-b.sock")
        try await start("sub", pane: "w1:p2", socket: "/tmp/herdr-a.sock", agent: "a1")
        try await start("bg", pane: "w1:p2", socket: "/tmp/herdr-a.sock", job: "/tmp/jobs/bg")
        try await start("s2", pane: "w1:p2", socket: "/tmp/herdr-a.sock")
        let reports = await iterator.next() ?? []
        #expect(reports.map(\.pane) == ["w1:p2"])
        #expect(reports.map(\.session) == ["s2"])
    }

    @Test func statuslineCapturesAndLogsFailure() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = Self.hooks.appending(path: "herdr-view-statusline.sh").path
        let (ok, okOut) = try launch(script, ["echo shown"], input: ["session_id": "s1", "model": ["id": "m"]])
        await exit(ok)
        #expect(String(decoding: try okOut.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) == "shown\n")
        let captured = try JSONValue.parse(Data(contentsOf: directory.appending(path: "status/s1.json")))
        #expect(captured["model"]?["id"] == "m")

        let log = directory.appending(path: "logs/statusline.log")
        let (bad, _) = try launch(script, [], input: ["model": ["id": "m"]])
        await exit(bad)
        #expect(try String(contentsOf: log, encoding: .utf8).contains("no usable session_id"))
        let settings = directory.appending(path: "settings.json")
        try (["statusLine": ["command": .string("'\(script)' 'ccstatusline'")]] as JSONValue).data().write(to: settings)
        guard case let .broken(_, reason) = try HookInstallation.read(settings: settings, bridge: directory)
            .states[.statusline] else { Issue.record("statusline not broken"); return }
        #expect(reason.contains("no usable session_id"))

        let (again, _) = try launch(script, [], input: ["session_id": "s1"])
        await exit(again)
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    @Test func statuslineSubdirectoryEmptySessionAndMissingPython() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = Self.hooks.appending(path: "herdr-view-statusline.sh").path
        let base = directory.appending(path: "antigravity")
        let (captured, _) = try launch(script, ["--subdirectory", "antigravity"], input: ["session_id": "c1"])
        await exit(captured)
        #expect(FileManager.default.fileExists(atPath: base.appending(path: "status/c1.json").path))

        // Antigravity reports an empty session_id before the first prompt: no capture, no failure.
        let (empty, emptyOut) = try launch(script, ["--subdirectory", "antigravity", "echo shown"], input: ["session_id": ""])
        await exit(empty)
        #expect(String(decoding: try emptyOut.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) == "shown\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.appending(path: "status").path) == ["c1.json"])
        let log = base.appending(path: "logs/statusline.log")
        #expect(!FileManager.default.fileExists(atPath: log.path))

        // A search path without python3: the log carries the shell error, and the wrapped command still runs.
        let (noPython, out) = try launch(
            script, ["--subdirectory", "antigravity", "echo shown"], input: ["session_id": "c2"], variables: ["PATH": "/bin"]
        )
        await exit(noPython)
        #expect(String(decoding: try out.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) == "shown\n")
        let reason = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(reason.contains("python3") && reason.contains("not found"))
    }

    func install(_ settings: URL) throws -> Int32 {
        let (process, _) = try launch("/bin/bash", [Self.root.appending(path: "scripts/install-hooks.sh").path, "--settings", settings.path], input: nil)
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test func installerRewritesStalePathsAndKeepsSymlink() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appending(path: "real.json"), link = directory.appending(path: "settings.json")
        let stale: JSONValue = [
            "statusLine": ["type": "command", "command": "'/moved/hooks/herdr-view-statusline.sh' 'ccstatusline --x '\\''y'\\'''"],
            "hooks": ["PermissionRequest": [["matcher": "*", "hooks": [["type": "command", "command": "python3 -I '/moved/hooks/herdr-view-hook.py'"]]]]],
        ]
        try stale.data().write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(try install(link) == 0)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        let command = try #require(try JSONValue.parse(Data(contentsOf: real))["statusLine"]?["command"]?.stringValue)
        #expect(HookInstallation.shellWords(command) == [Self.hooks.appending(path: "herdr-view-statusline.sh").path, "ccstatusline --x 'y'"])
        let installation = try HookInstallation.read(settings: link, bridge: directory)
        for component in HookInstallation.Component.allCases {
            #expect(installation.states[component] == .installed(path: Self.hooks.appending(path: component.script).path))
        }
    }

    @Test func installationReportsMissingAndBrokenScripts() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = directory.appending(path: "settings.json")
        #expect(try HookInstallation.read(settings: settings, bridge: directory).states[.permissions] == .missing)
        let script = directory.appending(path: "herdr-view-statusline.sh")
        try Data().write(to: script)
        let file: JSONValue = [
            "statusLine": ["command": .string("'\(script.path)'")],
            "hooks": ["PermissionRequest": [["hooks": [["command": "python3 -I '/gone/herdr-view-hook.py'"]]]]],
        ]
        try file.data().write(to: settings)
        let states = try HookInstallation.read(settings: settings, bridge: directory).states
        #expect(states[.permissions] == .broken(path: "/gone/herdr-view-hook.py", reason: "/gone/herdr-view-hook.py does not exist"))
        #expect(states[.statusline] == .broken(path: script.path, reason: "\(script.path) is not executable"))
        #expect(states[.stream] == .missing)
        #expect(states[.events] == .missing)
        let event = Self.hooks.appending(path: "herdr-view-event.py").path
        try (["hooks": ["PreCompact": [["hooks": [["command": .string("python3 -I '\(event)'")]]]]]] as JSONValue).data().write(to: settings)
        guard case .broken(event, _)? = try HookInstallation.read(settings: settings, bridge: directory).states[.events] else {
            Issue.record("compaction without PostCompact not broken"); return
        }
        try Data("{".utf8).write(to: settings)
        #expect(throws: ClaudeError.self) { try HookInstallation.read(settings: settings, bridge: directory) }
    }
}
