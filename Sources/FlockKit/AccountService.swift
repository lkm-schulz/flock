import AgentKit
import CodexKit
import Foundation
import HerdrKit

/// Account commands of one agent, independent of its sessions.
///
/// Contract:
/// - `report` changes nothing. `starting` permits starting the shared process of the agent for an exact answer.
///   `confirming` follows a turn that ran with outdated credentials: the shared process then needs a restart even when
///   it still names an account.
/// - `isSignedOut` answers for a session in `directory`, whose project can bring its own credentials.
/// - `signIn` calls `open` once the user can continue in the browser, with the page to open or nil when the agent opens
///   the page. It returns after the agent stored the new sign-in, and throws with the reason of the agent otherwise.
///   Cancelling the task ends the sign-in, and `open` isn't called any more. `replacing` marks a switch to another
///   account; the sign-in of Claude Code and Codex replaces the account anyway.
/// - Errors never contain a page address, a code, or a token.
/// - Processes run in `AccountDirectory`, so that no project settings apply.
protocol AccountService: Sendable {
    func report(starting: Bool, confirming: Bool) async throws -> AccountReport
    func isSignedOut(in directory: String) async throws -> Bool
    func signIn(method: String, replacing: Bool, open: @escaping @Sendable (URL?) -> Void) async throws
    func signOut() async throws
    /// Restarts the process all sessions share.
    func restart() async throws
    /// Running turns in the shared process, including those of other apps; nil when unknown.
    func runningTurns() async -> Int?
}

extension AccountService {
    func isSignedOut(in directory: String) async throws -> Bool { true }
    func restart() async throws { throw AgentError.unsupported("Restart") }
    func runningTurns() async -> Int? { nil }
}

/// Working directory of the account commands. Agents apply settings of the working directory, which can name commands to
/// run, so the directory must be out of reach for a sandboxed agent; the temporary directory is not.
enum AccountDirectory {
    static func path(in parent: URL = FlockPaths.directory) throws -> String {
        let url = parent.appending(path: "accounts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), chmod(url.path, 0o700) == 0 else {
            throw RuntimeError("\(url.path): not a private directory")
        }
        return url.path
    }
}

/// Address of a sign-in page. Only a web page over a secure connection may open in the browser.
func signInPage(_ address: String?) throws -> URL {
    guard let address, let url = URL(string: address), url.scheme?.lowercased() == "https",
          url.host()?.isEmpty == false, url.user() == nil else {
        throw RuntimeError("The agent returned no valid sign-in page")
    }
    return url
}

/// A short-lived agent process that exchanges JSON messages, one per line. Ends with the last reference.
private final class AgentProcess: Sendable {
    private let process: Process
    private let input: FileHandle
    private let messages: AsyncStream<JSONValue>
    private let name: String

    init(_ provider: Provider, arguments: [String], directory: String, environment: [String: String], executable: String? = nil) throws {
        name = provider.name
        process = Process()
        process.executableURL = URL(filePath: try executable ?? AgentCLI.executable(provider))
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        // The output of a sign-in can contain the page address.
        process.standardError = FileHandle.nullDevice
        input = stdin.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let (stream, sink) = AsyncStream<JSONValue>.makeStream()
        messages = stream
        try process.run()
        let output = stdout.fileHandleForReading
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = output.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    if let message = try? JSONValue.parse(buffer.prefix(upTo: end)) { sink.yield(message) }
                    buffer.removeSubrange(...end)
                }
            }
            sink.finish()
        }
    }

    deinit { stop() }

    func stop() {
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    /// Lets the process finish its work before it exits.
    func finish() async {
        try? input.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func send(_ message: JSONValue) throws {
        var line = try message.data()
        line.append(10)
        try input.write(contentsOf: line)
    }

    /// The next message that `match` accepts. One caller at a time.
    func next<T>(_ match: (JSONValue) throws -> T?) async throws -> T {
        for await message in messages {
            if let result = try match(message) { return result }
        }
        try Task.checkCancellation()
        throw RuntimeError("\(name) ended without an answer")
    }
}

/// Fails `body` after `limit`. `body` must react to cancellation.
func withDeadline<T: Sendable>(
    _ limit: Duration, _ failure: String, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(for: limit)
            throw RuntimeError(failure)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}

struct ClaudeAccount: AccountService {
    static let subscription = "claudeai"
    static let console = "console"

    var executable: String?
    var environment = ProcessInfo.processInfo.environment
    var state = FlockPaths.directory

    func report(starting: Bool, confirming: Bool) async throws -> AccountReport {
        try await AgentCLI.account(.claude, in: AccountDirectory.path())
    }

    func isSignedOut(in directory: String) async throws -> Bool {
        try await AgentCLI.account(.claude, in: directory) == .signedOut
    }

    func signIn(method: String, replacing: Bool, open: @escaping @Sendable (URL?) -> Void) async throws {
        // Hooks, MCP servers, and project settings have no part in a sign-in.
        let process = try AgentProcess(.claude, arguments: [
            "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "user", "--settings", #"{"disableAllHooks":true}"#,
        ], directory: AccountDirectory.path(in: state), environment: environment.filter { !$0.key.hasPrefix("HERDR_") && $0.key != "CLAUDECODE" }, executable: executable)
        defer { process.stop() }
        let page = try await withDeadline(.seconds(20), "Claude Code: sign-in timed out") {
            _ = try await Self.request(["subtype": "initialize"], id: "init", to: process)
            let reply = try await Self.request([
                "subtype": "claude_authenticate", "loginWithClaudeAi": .bool(method == Self.subscription),
            ], id: "sign-in", to: process)
            return try signInPage(reply["automaticUrl"]?.stringValue)
        }
        try Task.checkCancellation()
        open(page)
        _ = try await Self.request(["subtype": "claude_oauth_wait_for_completion"], id: "wait", to: process)
        await process.finish()
    }

    private static func request(_ request: JSONValue, id: String, to process: AgentProcess) async throws -> JSONValue {
        try process.send(["type": "control_request", "request_id": .string(id), "request": request])
        return try await process.next { message in
            guard let response = message["response"], response["request_id"]?.stringValue == id else { return nil }
            if response["subtype"] == "error" {
                throw RuntimeError(response["error"]?.stringValue ?? "Claude Code rejected the request")
            }
            return response["response"] ?? [:]
        }
    }

    func signOut() async throws {
        _ = try await AgentCLI.run(.claude, ["auth", "logout"], directory: AccountDirectory.path())
    }
}

/// Reads and changes the account in the app-server daemon, whose cached credentials every session uses.
struct CodexAccount: AccountService {
    static let chatGPT = "chatgpt"

    let home: URL
    let daemon: any CodexDaemonControl
    let connect: @Sendable () -> CodexClient
    /// Account a newly started Codex process uses, independent of the daemon.
    let stored: @Sendable () async throws -> AccountReport

    init(home: URL = CodexHome.defaultURL) {
        self.init(home: home, daemon: CodexDaemon(codexHome: home), connect: {
            CodexClient(transport: UnixWebSocketTransport(codexHome: home), clientName: "flock", clientTitle: "Flock")
        }, stored: { try await AgentCLI.account(.codex, in: AccountDirectory.path()) })
    }

    init(home: URL, daemon: any CodexDaemonControl, connect: @escaping @Sendable () -> CodexClient,
         stored: @escaping @Sendable () async throws -> AccountReport) {
        self.home = home
        self.daemon = daemon
        self.connect = connect
        self.stored = stored
    }

    private var hasServer: Bool {
        FileManager.default.fileExists(atPath: UnixWebSocketTransport.socketURL(codexHome: home).path)
    }

    func report(starting: Bool, confirming: Bool) async throws -> AccountReport {
        if starting { try await CodexRuntime.startDaemon(home: home) }
        else if !hasServer { return try await stored() }
        let reply = try await request("account/read")
        let identity = CodexIdentity(authFile: home.appending(path: "auth.json"))
        let account = reply["account"]
        let name: String? = switch account?["type"]?.stringValue {
        case "chatgpt": account?["email"]?.stringValue
        case "apiKey": "API key"
        case "amazonBedrock": "Amazon Bedrock"
        case "gcp": "Google Cloud"
        default: nil
        }
        if reply["requiresOpenaiAuth"]?.boolValue == false { return .external(provider: name ?? "Another model provider") }
        guard account?["type"] != nil else {
            guard case .signedIn = try await stored() else { return .signedOut }
            return .signedInElsewhere(running: nil, stored: identity?.name)
        }
        if identity?.differs(from: reply) == true { return .signedInElsewhere(running: name ?? "Unknown", stored: identity?.name) }
        if confirming {
            guard case .signedIn = try await stored() else { return .signedOut }
            return .signedInElsewhere(running: name ?? "Unknown", stored: identity?.name)
        }
        let plan = account?["planType"]?.stringValue.flatMap { $0 == "unknown" ? nil : $0.replacing("_", with: " ").capitalized }
        return .signedIn(name: name, plan: plan)
    }

    func signIn(method: String, replacing: Bool, open: @escaping @Sendable (URL?) -> Void) async throws {
        try await CodexRuntime.startDaemon(home: home)
        let client = connect()
        defer { client.stop() }
        let events = client.events()
        let reply = try await Self.request("account/login/start", ["type": .string(method)], on: client)
        guard let id = reply["loginId"]?.stringValue else { throw RuntimeError("Codex returned no sign-in") }
        do {
            let page = try signInPage(reply["authUrl"]?.stringValue)
            try Task.checkCancellation()
            open(page)
            for await event in events {
                switch event {
                case .notification("account/login/completed", let params) where params["loginId"]?.stringValue == id:
                    guard params["success"]?.boolValue == true else {
                        throw RuntimeError(params["error"]?.stringValue ?? "Codex rejected the sign-in")
                    }
                    return
                case .disconnected(let reason): throw RuntimeError(reason)
                default: break
                }
            }
            throw CancellationError()
        } catch {
            // The daemon outlives this connection and would keep waiting for the browser.
            await Task { _ = try? await Self.request("account/login/cancel", ["loginId": .string(id)], on: client) }.value
            throw error
        }
    }

    func signOut() async throws {
        if hasServer { _ = try await request("account/logout") }
        else { _ = try await AgentCLI.run(.codex, ["logout"], directory: AccountDirectory.path()) }
    }

    func restart() async throws { try await daemon.restart() }

    func runningTurns() async -> Int? {
        guard hasServer else { return 0 }
        let client = connect()
        defer { client.stop() }
        do {
            var threads: [String] = [], cursor: JSONValue = .null
            repeat {
                let page = try await Self.request("thread/loaded/list", ["cursor": cursor], on: client)
                guard let ids = page["data"]?.arrayValue else { return nil }
                threads += ids.compactMap(\.stringValue)
                cursor = page["nextCursor"] ?? .null
            } while cursor != .null
            var active: [String: String?] = [:]
            for id in threads {
                let reply = try await Self.request("thread/read", ["threadId": .string(id), "includeTurns": false], on: client)
                guard let thread = reply["thread"] else { return nil }
                if thread["status"]?["type"] == "active" { active[id] = thread["parentThreadId"]?.stringValue }
            }
            // The turn of a subagent belongs to the turn of its parent, unless the parent already finished.
            return active.values.count { parent in parent.map { active[$0] == nil } ?? true }
        } catch { return nil }
    }

    private func request(_ method: String) async throws -> JSONValue {
        let client = connect()
        defer { client.stop() }
        return try await Self.request(method, [:], on: client)
    }

    private static func request(_ method: String, _ params: JSONValue, on client: CodexClient) async throws -> JSONValue {
        // Stopping the client also ends a request that never gets an answer.
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            client.stop()
        }
        defer { deadline.cancel() }
        return try await client.request(method, params)
    }
}

/// Talks to a separate Agent Client Protocol server: running sessions stay untouched.
struct AntigravityAccount: AccountService {
    static let google = "oauth-personal"

    var executable: String?
    var state = FlockPaths.directory

    func report(starting: Bool, confirming: Bool) async throws -> AccountReport {
        do {
            // Needs a sign-in and, unlike `session/new`, leaves no session behind.
            try await run([("session/list", [:])], limit: .seconds(10))
            return .signedIn(name: nil)
        } catch is SignedOutError { return .signedOut }
    }

    func signIn(method: String, replacing: Bool, open: @escaping @Sendable (URL?) -> Void) async throws {
        // An existing sign-in would answer `authenticate` without a choice of account.
        try await run((replacing ? [("logout", [:])] : []) + [("authenticate", ["methodId": .string(method)])], limit: nil) {
            // Antigravity opens the page itself.
            open(nil)
        }
    }

    func signOut() async throws { try await run([("logout", [:])], limit: .seconds(10)) }

    /// Performs `calls` in order. `ready` runs before the last one.
    private func run(_ calls: [(method: String, params: JSONValue)], limit: Duration?, ready: () -> Void = {}) async throws {
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("HERDR_") }
        let process = try AgentProcess(.antigravity, arguments: ["acp"], directory: AccountDirectory.path(in: state), environment: environment, executable: executable)
        defer { process.stop() }
        let deadline = limit.map { limit in
            Task {
                try await Task.sleep(for: limit)
                process.stop()
            }
        }
        defer { deadline?.cancel() }
        let handshake: (method: String, params: JSONValue) = ("initialize", [
            "protocolVersion": 1, "clientCapabilities": [:], "clientInfo": ["name": "flock", "version": "1"],
        ])
        for (index, call) in ([handshake] + calls).enumerated() {
            if index == calls.count {
                try Task.checkCancellation()
                ready()
            }
            try process.send(["jsonrpc": "2.0", "id": .int(index), "method": .string(call.method), "params": call.params])
            try await process.next { message -> Void? in
                guard message["id"]?.intValue == index, message["method"] == nil else { return nil }
                guard let error = message["error"] else { return () }
                if let signedOut = SignedOutError(error) { throw signedOut }
                throw RuntimeError(error["message"]?.stringValue ?? "Antigravity rejected the request")
            }
        }
    }
}

extension Provider {
    /// Wording of the command line of each agent, checked against Codex 0.180.0, Claude Code 2.1.356, and
    /// Antigravity 1.5.24.
    package var signInPrompt: SignInPrompt? {
        switch self {
        case .codex: SignInPrompt(
            message: "Sign in with ChatGPT to use Codex as part of your paid plan",
            methods: [.init(id: CodexAccount.chatGPT, title: "Sign in with ChatGPT")],
            waiting: "Finish signing in via your browser"
        )
        case .claude: SignInPrompt(
            message: "Select login method:",
            methods: [
                .init(id: ClaudeAccount.subscription, title: "Claude account with subscription"),
                .init(id: ClaudeAccount.console, title: "Anthropic Console account"),
            ],
            waiting: "Waiting for you to sign in with your browser"
        )
        case .antigravity: SignInPrompt(
            message: "Log in with your Google account",
            methods: [.init(id: AntigravityAccount.google, title: "Log in with Google")],
            waiting: "Waiting for authentication…",
            switching: "This signs you out of the current account first. If you cancel after that, Antigravity stays signed out."
        )
        case .terminal: nil
        }
    }

    var accountService: (any AccountService)? {
        switch self {
        case .claude: ClaudeAccount()
        case .codex: CodexAccount()
        case .antigravity: AntigravityAccount()
        case .terminal: nil
        }
    }
}
