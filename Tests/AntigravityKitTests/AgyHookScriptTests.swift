@testable import AntigravityKit
import Foundation
import HerdrKit
import HookBridgeKit
import Testing

/// Runs `hooks/herdr-view-agy-hook.py`, installed into a temporary gemini home, against `FileRequestBridge`.
@Suite struct AgyHookScriptTests {
    static let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "hooks/\(AntigravitySetup.hookScriptName)")
    static let conversation = "00000000-0000-4000-8000-000000000003"
    /// Answer for a call the hook does not forward: the CLI policy decides.
    static let policy: JSONValue = ["decision": "allow"]
    /// Answer for every other way out without an app answer: the terminal dialog.
    static let fallback: JSONValue = ["decision": "ask"]

    let root = FileManager.default.temporaryDirectory.appending(path: "agy-hook-\(UUID().uuidString)")
    var appDirectory: URL { root.appending(path: "app") }
    var bridgeDirectory: URL { appDirectory.appending(path: "antigravity") }
    var home: GeminiHome { GeminiHome(url: root.appending(path: ".gemini")) }

    init() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: bridgeDirectory.appending(path: "status"), withIntermediateDirectories: true)
        try fm.copyItem(at: Self.script, to: home.hookScript)
    }

    func writeStatus(_ status: JSONValue) throws {
        try status.data().write(to: bridgeDirectory.appending(path: "status/\(Self.conversation).json"))
    }

    func heartbeat() throws {
        try Data().write(to: bridgeDirectory.appending(path: "alive"))
    }

    /// Runs the hook on the run_command fixture; returns the process and its stdout.
    func launch(_ hook: JSONValue? = nil, wait: String = "10") throws -> (Process, Pipe) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", home.hookScript.path]
        var environment = ProcessInfo.processInfo.environment
        environment["HERDR_VIEW_DIR"] = appDirectory.path
        environment["HERDR_VIEW_AGY_WAIT"] = wait
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: (hook ?? fixtureJSON("pretooluse-run-command")).data())
        try stdin.fileHandleForWriting.close()
        return (process, stdout)
    }

    func output(_ launched: (Process, Pipe)) async throws -> JSONValue {
        while launched.0.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        return try JSONValue.parse(launched.1.fileHandleForReading.readToEnd() ?? Data())
    }

    var hookLog: URL { bridgeDirectory.appending(path: "logs/hook.log") }

    /// Lines of the hook log as (level, reason).
    func logLines() throws -> [(level: String, reason: String)] {
        guard FileManager.default.fileExists(atPath: hookLog.path) else { return [] }
        return try String(contentsOf: hookLog, encoding: .utf8).split(separator: "\n").map { line in
            let parts = line.split(separator: " ", maxSplits: 2)
            return (String(parts[1]), parts.count > 2 ? String(parts[2]) : "")
        }
    }

    /// One `forwards(hook, mode, settings)` case: tool name, arguments, mode, CLI settings and the expected result.
    struct Case {
        var tool: String
        var args: JSONValue
        var mode: String
        var settings: JSONValue = [:]
        var forwards: Bool
    }

    static let workspace = "/tmp/agylab/ws"
    static func command(_ line: String) -> JSONValue { ["CommandLine": .string(line)] }
    static func path(_ path: String) -> JSONValue { ["Path": .string(path)] }
    static func permissions(_ key: String, _ rules: String...) -> JSONValue {
        ["permissions": .object([key: .array(rules.map(JSONValue.string))])]
    }

    static let cases: [Case] = [
        // Commands: Ask unless auto mode, an allow rule or a tool permission that runs them.
        Case(tool: "run_command", args: command("ls -l"), mode: "default", forwards: true),
        Case(tool: "run_command", args: command("ls -l"), mode: "accept-edits", forwards: true),
        Case(tool: "run_command", args: command("ls -l"), mode: "plan", forwards: true),
        Case(tool: "run_command", args: command("ls -l"), mode: "auto", forwards: false),
        Case(tool: "run_command", args: command("ls -l"), mode: "default", settings: permissions("allow", "command(ls)"), forwards: false),
        Case(tool: "run_command", args: command("git push"), mode: "default", settings: permissions("allow", "command(git status)"), forwards: true),
        Case(tool: "run_command", args: command("lsof"), mode: "default", settings: permissions("allow", "command(ls)"), forwards: true),
        Case(tool: "run_command", args: command("ls; rm -rf x"), mode: "default", settings: permissions("allow", "command(ls)"), forwards: true),
        Case(tool: "run_command", args: command("echo $(id)"), mode: "default", settings: permissions("allow", "command(echo $(id))"), forwards: false),
        Case(tool: "run_command", args: command("git log"), mode: "default", settings: permissions("allow", "command(regex:git (log|status))"), forwards: false),
        // The docs give two readings of regex rules (per word and full line); a match under one only is forwarded.
        Case(tool: "run_command", args: command("git log -n 1"), mode: "default", settings: permissions("allow", "command(regex:git (log|status))"), forwards: true),
        Case(tool: "run_command", args: command("git push"), mode: "default", settings: permissions("allow", "command(regex:git (log|status))"), forwards: true),
        Case(tool: "run_command", args: command("ls -l"), mode: "auto", settings: permissions("ask", "command(ls)"), forwards: false),
        Case(tool: "run_command", args: command("ls -l"), mode: "default", settings: permissions("deny", "command(ls)"), forwards: false),
        Case(tool: "run_command", args: command("ls -l"), mode: "default", settings: ["toolPermission": "always-proceed"], forwards: false),
        Case(tool: "run_command", args: command("ls -l"), mode: "default", settings: ["toolPermission": "proceed-in-sandbox"], forwards: true),
        Case(tool: "run_command", args: command("ls -l"), mode: "default", settings: ["toolPermission": "proceed-in-sandbox", "enableTerminalSandbox": true], forwards: false),
        Case(tool: "run_command", args: command("ls -l"), mode: "auto", settings: ["toolPermission": "strict"], forwards: true),
        // Writes: diff review in default and plan mode; workspace edits run in accept-edits and auto mode.
        Case(tool: "write_file", args: path("\(workspace)/a.txt"), mode: "default", forwards: true),
        Case(tool: "edit_file", args: path("\(workspace)/a.txt"), mode: "plan", forwards: true),
        Case(tool: "edit_file", args: path("\(workspace)/a.txt"), mode: "accept-edits", forwards: false),
        Case(tool: "write_file", args: path("\(workspace)/a.txt"), mode: "auto", forwards: false),
        Case(tool: "write_file", args: path("/etc/a.txt"), mode: "auto", forwards: true),
        Case(tool: "write_file", args: path("/etc/a.txt"), mode: "accept-edits", forwards: true),
        Case(tool: "write_file", args: path("/etc/a.txt"), mode: "auto", settings: ["allowNonWorkspaceAccess": true], forwards: false),
        Case(tool: "write_file", args: path("\(workspace)/a.txt"), mode: "default", settings: permissions("allow", "write_file(\(workspace))"), forwards: false),
        Case(tool: "write_file", args: path("\(workspace)/a.txt"), mode: "default", settings: permissions("deny", "read_file(\(workspace))"), forwards: false),
        Case(tool: "write_file", args: path("\(workspace)/a.txt"), mode: "default", settings: ["toolPermission": "always-proceed"], forwards: true),
        // Reads: run inside the workspace, and outside it in auto mode.
        Case(tool: "read_file", args: path("\(workspace)/a.txt"), mode: "default", forwards: false),
        Case(tool: "read_file", args: path("/etc/hosts"), mode: "default", forwards: true),
        Case(tool: "read_file", args: path("/etc/hosts"), mode: "auto", forwards: false),
        Case(tool: "read_file", args: path("/etc/hosts"), mode: "default", settings: permissions("allow", "write_file(/etc)"), forwards: false),
        Case(tool: "read_file", args: path("\(workspace)/a.txt"), mode: "default", settings: ["toolPermission": "strict", "permissions": ["allow": ["read_file(/)"]]], forwards: true),
        // MCP and web: Ask unless an allow rule or always-proceed.
        Case(tool: "call_mcp_tool", args: ["ServerName": "github", "ToolName": "get_issue"], mode: "auto", forwards: true),
        Case(tool: "call_mcp_tool", args: ["ServerName": "github", "ToolName": "get_issue"], mode: "default", settings: permissions("allow", "mcp(github/*)"), forwards: false),
        Case(tool: "mcp_github_get_issue", args: [:], mode: "default", settings: permissions("allow", "mcp(github/get_issue)"), forwards: false),
        Case(tool: "search_web", args: ["query": "swift"], mode: "default", forwards: true),
        Case(tool: "search_web", args: ["query": "swift"], mode: "default", settings: ["toolPermission": "always-proceed"], forwards: false),
        Case(tool: "read_url_content", args: ["Url": "https://docs.example.com/a"], mode: "default", settings: permissions("allow", "read_url(example.com)"), forwards: false),
        // Tools without a permission: never asked; unknown tools: forwarded, since their policy is unknown.
        Case(tool: "ask_question", args: [:], mode: "default", forwards: false),
        Case(tool: "manage_task", args: [:], mode: "default", settings: ["toolPermission": "strict"], forwards: false),
        Case(tool: "schedule", args: [:], mode: "default", forwards: true),
    ]

    @Test func forwardsExactlyWhatTheCLIAsks() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let input: JSONValue = .array(Self.cases.map { c in
            [
                "hook": ["toolCall": ["name": .string(c.tool), "args": c.args], "workspacePaths": [.string(Self.workspace)]],
                "mode": .string(c.mode), "settings": c.settings,
            ]
        })
        let driver = """
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("hook", sys.argv[1])
        hook = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hook)
        print(json.dumps([bool(hook.forwards(c["hook"], c["mode"], c["settings"])) for c in json.load(sys.stdin)]))
        """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", driver, home.hookScript.path]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: input.data())
        try stdin.fileHandleForWriting.close()
        let data = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let results = try #require(try JSONValue.parse(data).arrayValue)
        #expect(results.count == Self.cases.count)
        for (c, result) in zip(Self.cases, results) {
            #expect(result.boolValue == c.forwards, "\(c.tool) \(c.args) in \(c.mode) with \(c.settings)")
        }
    }

    @Test func logsEveryFallbackWithItsReason() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try heartbeat()
        // No statusline capture: the mode is unknown.
        #expect(try await output(launch()) == Self.fallback)
        var last = try #require(try logLines().last)
        #expect(last.level == "failure" && last.reason.contains("No statusline captured"))
        // Input without a usable conversation.
        var hook = try #require(try fixtureJSON("pretooluse-run-command").objectValue)
        hook["conversationId"] = "../x"
        #expect(try await output(launch(.object(hook))) == Self.fallback)
        last = try #require(try logLines().last)
        #expect(last.level == "failure" && last.reason.contains("conversationId"))
        // Settings that are not JSON: the reason names the file.
        try writeStatus(["conversation_id": .string(Self.conversation)])
        try FileManager.default.createDirectory(
            at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("{".utf8).write(to: home.settingsFile)
        #expect(try await output(launch()) == Self.fallback)
        last = try #require(try logLines().last)
        #expect(last.level == "failure" && last.reason.contains(home.settingsFile.lastPathComponent))
        // A policy release after a failure marks the failure resolved.
        try (["permissions": ["allow": ["command(ls)"]]] as JSONValue).data().write(to: home.settingsFile)
        #expect(try await output(launch()) == Self.policy)
        last = try #require(try logLines().last)
        #expect(last.level == "ok")
        // The app not running is information, not a failure.
        try FileManager.default.removeItem(at: home.settingsFile)
        try FileManager.default.removeItem(at: bridgeDirectory.appending(path: "alive"))
        #expect(try await output(launch()) == Self.fallback)
        last = try #require(try logLines().last)
        #expect(last.level == "info" && last.reason.contains("not running"))
    }

    @Test func asksWhenForwardedCallFindsNoApp() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeStatus(["conversation_id": .string(Self.conversation)])
        #expect(try await output(launch()) == Self.fallback)
    }

    @Test func asksWithoutStatusAndLeavesUnforwardedCallToPolicy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try heartbeat()
        #expect(try await output(launch()) == Self.fallback)
        try writeStatus(["cycle_mode": "auto"])
        #expect(try await output(launch()) == Self.policy)
    }

    @Test func asksOnUnexpectedError() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try heartbeat()
        try writeStatus(["conversation_id": .string(Self.conversation)])
        // An unmatched IPv6 bracket makes urlparse raise ValueError across Python versions.
        var hook = try #require(try fixtureJSON("pretooluse-run-command").objectValue)
        hook["toolCall"] = ["name": "read_url_content", "args": ["Url": "https://[invalid/"]]
        #expect(try await output(launch(.object(hook))) == Self.fallback)
        let last = try #require(try logLines().last)
        #expect(last.level == "failure" && last.reason.contains("ValueError"))
    }

    /// Launches the hook on a forwarded call and returns it once its request file exists.
    func launchForwarded(wait: String = "10") async throws -> ((Process, Pipe), FileRequestBridge, BridgeRequest) {
        let bridge = FileRequestBridge(directory: bridgeDirectory)
        var iterator = bridge.requests().makeAsyncIterator()
        _ = await iterator.next()
        let launched = try launch(wait: wait)
        var files: [BridgeRequest] = []
        let deadline = Date().addingTimeInterval(5)
        while files.isEmpty, Date() < deadline { files = await iterator.next() ?? [] }
        return (launched, bridge, try #require(files.first))
    }

    @Test func asksWhenForwardedCallEndsWithoutAppAnswer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try heartbeat()
        try writeStatus(["conversation_id": .string(Self.conversation)])
        // Timeout.
        var (launched, bridge, file) = try await launchForwarded(wait: "1")
        #expect(try await output(launched) == Self.fallback)
        #expect(try #require(try logLines().last).reason.contains("did not answer"))
        // An answer without a decision.
        (launched, bridge, file) = try await launchForwarded()
        try bridge.respond(to: file.id, with: [:])
        #expect(try await output(launched) == Self.fallback)
        #expect(try #require(try logLines().last).reason.contains("without a decision"))
        // The app quits while the hook waits.
        (launched, bridge, file) = try await launchForwarded()
        try FileManager.default.removeItem(at: bridgeDirectory.appending(path: "alive"))
        #expect(try await output(launched) == Self.fallback)
        #expect(try #require(try logLines().last).reason.contains("quit"))
        // The CLI stops the hook.
        try heartbeat()
        (launched, bridge, file) = try await launchForwarded()
        launched.0.terminate()
        #expect(try await output(launched) == Self.fallback)
        #expect(try #require(try logLines().last).reason.contains("signal"))
        // The app releases the call to the terminal.
        (launched, bridge, file) = try await launchForwarded()
        try bridge.respond(to: file.id, with: RequestMapper.output(for: .release))
        #expect(try await output(launched) == Self.fallback)
    }

    @Test func allowRuleInSettingsSkipsForwarding() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try heartbeat()
        try writeStatus(["conversation_id": .string(Self.conversation)])
        try FileManager.default.createDirectory(
            at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try (["permissions": ["allow": ["command(ls)"]]] as JSONValue).data().write(to: home.settingsFile)
        #expect(try await output(launch()) == Self.policy)
    }

    @Test func forwardsCommandInDefaultModeAndPrintsAnswer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeStatus(["conversation_id": .string(Self.conversation)])
        let bridge = FileRequestBridge(directory: bridgeDirectory)
        var iterator = bridge.requests().makeAsyncIterator()
        _ = await iterator.next()
        let launched = try launch()
        var files: [BridgeRequest] = []
        let deadline = Date().addingTimeInterval(5)
        while files.isEmpty, Date() < deadline { files = await iterator.next() ?? [] }
        let file = try #require(files.first)
        #expect(file.pid == launched.0.processIdentifier)
        let request = try #require(RequestMapper.request(file))
        #expect(request.itemID == "tool-8")
        try bridge.respond(to: file.id, with: RequestMapper.output(for: .choose(optionID: RequestMapper.denyOption)))
        let printed = try await output(launched)
        #expect(printed["decision"] == "deny")
        #expect(try FileManager.default.contentsOfDirectory(atPath: bridgeDirectory.appending(path: "requests").path).isEmpty)
    }
}
