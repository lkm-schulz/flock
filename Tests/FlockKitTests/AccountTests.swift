import AgentKit
import CodexKit
@testable import FlockKit
import Foundation
import HerdrKit
import Synchronization
import Testing
import TestSupport

struct AccountStateTests {
    private static let missing = "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, url: https://api.openai.com/v1/responses"
    private static let otherAccount = "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
    private static let elsewhere = AccountReport.signedInElsewhere(running: "a@example.com", stored: "b@example.com")

    private static let messages: [(Provider, String, SignInFailure?)] = [
        (.codex, missing, .outdated),
        (.codex, "Retrying · " + missing, .outdated),
        (.codex, "Retry failed · " + missing + "\nToo many failed attempts", .outdated),
        (.codex, otherAccount, .outdated),
        (.codex, "Your access token could not be refreshed. Please log out and sign in again.", .refused),
        (.codex, "unexpected status 401 Unauthorized: Incorrect API key provided: sk-x", .refused),
        (.claude, "Not logged in · Please run /login", .refused),
        (.claude, "Failed to authenticate. API Error: 401 OAuth token has expired.", .refused),
        (.codex, "unexpected status 429 Too Many Requests", nil),
        (.codex, "unexpected status 401 Unauthorized: url: https://mcp.example.com", nil),
        (.codex, "MCP server github: please sign in again", nil),
        (.codex, "Command failed: " + missing, nil),
        (.claude, "API Error: 529 Overloaded", nil),
        (.claude, "Invalid API key · Fix external API key", nil),
        (.claude, "The hook said: Please run /login", nil),
        (.antigravity, "Authentication required", nil),
    ]

    @Test(arguments: messages)
    func detectsOnlyKnownSignInFailures(_ provider: Provider, _ message: String, _ expected: SignInFailure?) {
        #expect(SignInFailure(provider, notice: Notice(kind: .apiError, text: message)) == expected)
        // A warning is an attempt, not the end of the turn.
        #expect(SignInFailure(provider, notice: Notice(kind: .warning, text: message)) == nil)
    }

    @Test func detectsOnlyTheAuthenticationErrorOfAntigravity() {
        #expect(SignedOutError(["code": -32000, "message": "Authentication required"]) != nil)
        #expect(SignedOutError(["code": -32000, "message": "Model overloaded"]) == nil)
        #expect(SignedOutError(["code": -32603, "message": "Authentication required"]) == nil)
    }

    /// Answers of the gate to two messages in a row.
    private func gate(_ state: inout AccountState) -> [Bool] { [state.refuses(), state.refuses()] }

    @Test func failedTurnNeverChangesTheStatus() {
        var state = AccountState()
        let counts = state.fail(.refused, in: "s")
        #expect(counts && state.status == .unknown && state.failed == ["s"])
        state.receive(.signedIn(name: "a"))
        // The next message goes out, but the chat still offers to sign in.
        #expect(gate(&state) == [false, false] && state.failed == ["s"])
        state.retry(in: "s")
        #expect(state.failed.isEmpty)
    }

    @Test func otherSignInClearsFailures() {
        var state = AccountState()
        state.receive(.signedIn(name: "a", revision: "1"))
        _ = state.fail(.refused, in: "s")
        state.receive(.signedIn(name: "a", revision: "1"))
        #expect(state.failed == ["s"])
        state.receive(.signedIn(name: "a", revision: "2"))
        #expect(state.failed.isEmpty)
    }

    @Test func signedOutAlwaysRefuses() {
        var state = AccountState()
        state.receive(.signedOut)
        #expect(gate(&state) == [true, true])
        state.receive(.signedInElsewhere(running: nil, stored: "b"))
        #expect(state.status == .restartRequired)
        #expect(gate(&state) == [true, true])
        state.receive(.signedIn(name: "a"))
        #expect(gate(&state) == [false, false])
    }

    @Test func restartIsOfferedOnceForEachReportOrFailure() {
        var state = AccountState()
        state.receive(Self.elsewhere)
        #expect(gate(&state) == [true, false])
        state.receive(Self.elsewhere)
        #expect(gate(&state) == [false, false])
        _ = state.fail(.outdated, in: "s")
        #expect(gate(&state) == [true, false])
    }

    @Test func restartThatChangedNothingIsNotOfferedAgain() {
        var state = AccountState()
        state.receive(Self.elsewhere)
        _ = state.fail(.outdated, in: "s")
        #expect(state.outdated)
        state.restart()
        #expect(!state.outdated && state.failed.isEmpty)
        state.receive(Self.elsewhere)
        #expect(gate(&state) == [false, false] && state.status == .signedIn)
        _ = state.fail(.outdated, in: "s")
        #expect(!state.outdated && state.status == .signedIn)
        state.succeed(in: "s")
        state.receive(Self.elsewhere)
        #expect(state.status == .signedIn)
        // Without any account in the shared process, only a sign-in helps.
        state.restart()
        state.receive(.signedInElsewhere(running: nil, stored: "b"))
        #expect(state.status == .signedOut)
    }

    @Test func externalCredentialsKeepTheirErrors() {
        var state = AccountState()
        state.receive(.external(provider: "Amazon Bedrock"))
        let counts = state.fail(.outdated, in: "s")
        #expect(!counts && !state.isBlocked && state.failed.isEmpty)
    }

    @Test func answerEndsFailureOfItsSession() {
        var state = AccountState()
        state.receive(.signedIn(name: nil))
        _ = state.fail(.outdated, in: "a")
        _ = state.fail(.outdated, in: "b")
        state.succeed(in: "a")
        #expect(!state.outdated && state.failed == ["b"])
    }

    @Test func heldActionRunsOnce() {
        var held = HeldAction("send")
        #expect(held.take() == "send")
        #expect(held.take() == nil)
        held = HeldAction("send")
        held.discard()
        #expect(held.take() == nil)
    }
}

private final class FakeAccount: AccountService {
    /// Nil fails the check.
    let report: Mutex<AccountReport?>
    let projectChecks = Mutex<[String]>([])
    /// Projects with their own credentials.
    let ownCredentials = Mutex<Set<String>>([])
    let finish = AsyncStream<String?>.makeStream()
    let calls = Mutex<[String]>([])
    let checks = Mutex(0)
    let turns = Mutex<Int?>(2)

    init(_ report: AccountReport?) { self.report = Mutex(report) }

    func set(_ next: AccountReport?) { report.withLock { $0 = next } }

    func report(starting: Bool, confirming: Bool) throws -> AccountReport {
        checks.withLock { $0 += 1 }
        guard let report = report.withLock({ $0 }) else { throw RuntimeError("no answer") }
        if confirming, case .signedIn(let name, _, _) = report { return .signedInElsewhere(running: name, stored: name) }
        return report
    }
    func isSignedOut(in directory: String) -> Bool {
        projectChecks.withLock { $0.append(directory) }
        return !ownCredentials.withLock { $0.contains(directory) }
    }
    func signIn(method: String, replacing: Bool, open: @escaping @Sendable (URL?) -> Void) async throws {
        calls.withLock { $0.append("sign-in \(method)") }
        open(URL(string: "https://example.com/login"))
        for await problem in finish.stream {
            if let problem { throw RuntimeError(problem) }
            set(.signedIn(name: "a@example.com"))
            return
        }
        calls.withLock { $0.append("ended") }
        throw CancellationError()
    }
    func signOut() { set(.signedOut) }
    func restart() {
        calls.withLock { $0.append("restart") }
        set(.signedIn(name: "a@example.com"))
    }
    func runningTurns() -> Int? { turns.withLock { $0 } }
}

private actor Agent: AgentRuntime {
    var prompts: [String] = []
    var log: [String] = []
    var starts = 0
    private var hangs = false
    private var failsRewind = false
    private var sink: (@Sendable (AgentEvent) -> Void)?

    func hang() { hangs = true }
    func failRewind() { failsRewind = true }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) async throws {
        starts += 1
        log.append("start")
        sink = emit
        if hangs { try await Task.sleep(for: .seconds(60)) }
        emit(.identity(resume ?? "id"))
        emit(.status(.idle))
    }
    func prepareFork(_ settings: ForkSettings) { log.append("model \(settings.model ?? "nil")") }
    func submit(_ prompt: PromptSubmission) {
        prompts.append(prompt.text)
        log.append("prompt \(prompt.text)")
    }
    func perform(_ action: AgentAction) throws -> FlockUpdate {
        switch action {
        case .rewind(let id, _):
            if failsRewind { throw RuntimeError("busy") }
            log.append("rewind \(id)")
        case let .setting(id, value): log.append("\(id.rawValue) \(value)")
        default: break
        }
        return FlockUpdate()
    }
    func interrupt() {}
    func answer(id: String, choice: String) {}
    func stop() {}
    func publish(_ events: [AgentEvent]) { for event in events { sink?(event) } }
}

struct AccountEngineTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private struct Setup {
        let engine: SessionEngine
        let agent: Agent
        let account: FakeAccount
        let session: String
        let provider: Provider

        func overview() async throws -> AccountOverview {
            try #require(try await engine.perform(.accounts(watching: [])).accounts)
        }

        func current() async throws -> AgentAccount {
            try #require(try await overview().accounts[provider.kind.rawValue])
        }

        func eventually(_ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Condition not met")
        }
    }

    private func setUp(_ provider: Provider, _ report: AccountReport) async throws -> Setup {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let agent = Agent(), account = FakeAccount(.signedIn(name: nil))
        let engine = SessionEngine(file: RecoveryFile(url: directory.appending(path: "state.json")),
                                   accountService: { $0 == provider ? account : nil }) { _ in agent }
        let space = try #require(try await engine.perform(.openWorkspace(directory: directory.path)).selected)
        let id = try #require(try await engine.perform(.create(
            workspace: space, name: "Agent", provider: provider, directory: directory.path, resume: nil
        )).selected)
        let setup = Setup(engine: engine, agent: agent, account: account, session: id, provider: provider)
        try await setup.eventually { try await engine.perform(.chat(session: id, revision: nil)).chat?.status == "idle" }
        // A signed-out agent can't open a session.
        account.set(report)
        _ = try await engine.perform(.account(provider, .check))
        return setup
    }

    private func user(_ prompt: PromptSubmission, id: String = "user") -> ConversationItem {
        .init(id: id, content: .userPrompt(UserPrompt(parts: [.typed(prompt.text)], clientID: prompt.clientID)))
    }

    private func error(_ text: String, id: String = "error", kind: Notice.Kind = .apiError) -> ConversationItem {
        .init(id: id, content: .notice(Notice(kind: kind, text: text)))
    }

    private static let loggedOut = "Not logged in · Please run /login"
    private static let unauthorized = "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header"
    private static func explanation(_ agent: String) -> String { "Stopped because \(agent) was signed out" }

    /// Item IDs, with the text of notices.
    private func items(_ setup: Setup) async throws -> [String] {
        let chat = try await setup.engine.perform(.chat(session: setup.session, revision: nil)).chat
        return (chat?.conversation?.items ?? []).map { item in
            if case .notice(let notice) = item.content { "\(item.id): \(notice.text)" } else { item.id }
        }
    }

    private func submit(_ text: String, _ setup: Setup) async throws -> PromptSubmission {
        let prompt = PromptSubmission(text: text)
        let update = try await setup.engine.perform(.submit(session: setup.session, prompt: prompt))
        #expect(update.signInRequired == nil)
        return prompt
    }

    @Test func signedOutAgentGetsNoMessage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.codex, .signedIn(name: "a"))
        setup.account.set(.signedOut)
        _ = try await setup.engine.perform(.account(.codex, .check))
        let prompt = PromptSubmission(text: "hello")
        let refused = try await setup.engine.perform(.submit(session: setup.session, prompt: prompt))
        #expect(refused.signInRequired == SignInRequired(kind: .codex, agent: "Codex", restart: false))
        #expect(await setup.agent.prompts.isEmpty)

        // The reply of the sign-in holds the page once; polled accounts never do.
        let reply = try await setup.engine.perform(.account(.codex, .signIn(method: "chatgpt"))).accounts
        #expect(reply?.page?.host() == "example.com")
        #expect(reply?.accounts["codex"]?.activity == .signingIn)
        #expect(try await setup.overview().page == nil)
        setup.account.finish.continuation.yield(nil)
        try await setup.eventually { try await setup.current().completed == 1 }
        #expect(try await setup.current().status == .signedIn)
        // The service leaves sending again to the app.
        #expect(await setup.agent.prompts.isEmpty)
        _ = try await submit("hello", setup)
        #expect(await setup.agent.prompts == ["hello"])
    }

    @Test func everyRequestPassesTheSameGate() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedIn(name: "a"))
        setup.account.set(.signedOut)
        _ = try await setup.engine.perform(.account(.claude, .check))
        let space = try #require(try await setup.engine.perform(.catalog).catalog?.workspaces.first?.id)
        let commands: [FlockCommand] = [
            .send(session: setup.session, text: "hi"), .action(session: setup.session, action: .sendNow(PromptSubmission(text: "hi"))),
            .fork(session: setup.session, beforePrompt: nil), .fresh(setup.session),
            .create(workspace: space, name: "New", provider: .claude, directory: directory.path, resume: nil),
        ]
        for command in commands {
            #expect(try await setup.engine.perform(command).signInRequired?.kind == .claude, "\(command)")
        }
        #expect(await setup.agent.starts == 1)
        #expect(await setup.agent.prompts.isEmpty)
    }

    @Test func projectAccountCheckWaitsForClaudeTrust() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = FakeAccount(.signedOut)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let engine = SessionEngine(file: RecoveryFile(url: directory.appending(path: "state.json")),
                                   accountService: { _ in account }, claudeTrust: trust) { _ in Agent() }
        let space = try #require(try await engine.perform(.openWorkspace(directory: directory.path)).selected)
        let id = try #require(try await engine.perform(.create(
            workspace: space, name: "Claude", provider: .claude, directory: directory.path, resume: nil
        )).selected)
        let folder = try #require(await engine.state.session(id)?.pendingClaudeTrust)
        #expect(account.projectChecks.withLock { $0.isEmpty })
        try trust.grant(folder)
        account.ownCredentials.withLock { _ = $0.insert(folder.path) }
        try await engine.requireAccount(.claude, in: directory.path, starting: true)
        #expect(account.projectChecks.withLock { $0 } == [folder.path])
    }

    @Test func projectWithOwnCredentialsAndFailedCheckNeverHoldAMessage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedIn(name: "a"))
        setup.account.set(.signedOut)
        _ = try await setup.engine.perform(.account(.claude, .check))
        setup.account.ownCredentials.withLock { _ = $0.insert(directory.path) }
        _ = try await submit("own", setup)
        setup.account.ownCredentials.withLock { $0 = [] }
        setup.account.set(nil)
        _ = try await submit("failed check", setup)
        #expect(await setup.agent.prompts == ["own", "failed check"])
        #expect(try await setup.current().checkProblem == "Couldn’t check the account: no answer")
    }

    @Test func failingCheckBacksOff() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.antigravity, .signedIn(name: nil))
        setup.account.set(nil)
        _ = try await setup.engine.perform(.account(.antigravity, .check))
        let before = setup.account.checks.withLock { $0 }
        for _ in 0 ..< 20 {
            _ = try await setup.overview()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(setup.account.checks.withLock { $0 } == before)
    }

    @Test func failedSignInAndCancelLeaveAgentSignedOut() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedOut)
        _ = try await setup.engine.perform(.account(.claude, .signIn(method: "claudeai")))
        _ = try await setup.engine.perform(.account(.claude, .cancel))
        var account = try await setup.current()
        #expect(account.activity == nil && account.problem == nil && account.completed == 0 && account.status == .signedOut)
        await #expect(throws: Never.self) { try await setup.engine.perform(.account(.claude, .signOut)) }
        account = try await setup.current()
        #expect(account.status == .signedOut)
    }

    @Test func stoppingTheServiceEndsASignIn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.codex, .signedOut)
        _ = try await setup.engine.perform(.account(.codex, .signIn(method: "chatgpt")))
        await setup.engine.stopAgents()
        #expect(setup.account.calls.withLock { $0 } == ["sign-in chatgpt", "ended"])
    }

    @Test func fruitlessTurnReturnsItsMessageAndExplainsTheError() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.codex, .signedIn(name: "a@example.com"))
        let prompt = try await submit("hello", setup)
        await setup.agent.publish([
            .conversation(.reset([error(Self.unauthorized, id: "old")], isComplete: true)),
            .conversation(.upsert([user(prompt)])), .status(.working),
            .conversation(.upsert([error("Retrying · " + Self.unauthorized, id: "retry", kind: .warning)])),
            .conversation(.upsert([error(Self.unauthorized)])),
            // Codex can repeat the final error.
            .conversation(.upsert([error(Self.unauthorized)])), .status(.idle),
        ])
        try await setup.eventually { try await setup.overview().returned.count == 1 }
        try await setup.eventually { try await setup.current().status == .restartRequired }
        #expect(try await setup.current().failedSessions == [setup.session])
        try await setup.eventually { try await setup.current().runningTurns == 2 }
        // The history keeps its error, and no attempt keeps the raw text.
        #expect(try await items(setup) == ["old: " + Self.unauthorized, "user", "error: " + Self.explanation("Codex")])
        // Nothing restarts, sends, or rewinds on its own.
        #expect(setup.account.calls.withLock { $0 }.isEmpty)
        #expect(await setup.agent.log == ["start", "prompt hello"])

        for _ in 0 ..< 2 {
            _ = try await setup.engine.perform(.promptReturned(session: setup.session, clientID: prompt.clientID, placed: true))
        }
        #expect(try await setup.overview().returned.isEmpty)
        #expect(await setup.agent.log == ["start", "prompt hello", "rewind user"])

        setup.account.turns.withLock { $0 = nil }
        _ = try await setup.engine.perform(.account(.codex, .check))
        #expect(try await setup.current().runningTurns == nil)
        // The restart is an offer: the next message goes out.
        let refused = try await setup.engine.perform(.submit(session: setup.session, prompt: PromptSubmission(text: "again")))
        #expect(refused.signInRequired?.restart == true)
        _ = try await submit("again", setup)
        await setup.agent.publish([.status(.idle)])

        _ = try await setup.engine.perform(.account(.codex, .restart))
        try await setup.eventually { try await setup.current().completed == 1 }
        #expect(setup.account.calls.withLock { $0 } == ["restart"])
        #expect(await setup.agent.starts == 2)
        #expect(await setup.agent.prompts == ["hello", "again"])
        #expect(try await setup.current().status == .signedIn)
    }

    @Test func messageThatFoundNoEmptyFieldStaysInTheConversation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedIn(name: "a"))
        let prompt = try await submit("hello", setup)
        await setup.agent.publish([
            .conversation(.reset([], isComplete: true)), .conversation(.upsert([user(prompt)])),
            .conversation(.upsert([error(Self.loggedOut)])), .status(.done),
        ])
        try await setup.eventually { try await setup.overview().returned.count == 1 }
        _ = try await setup.engine.perform(.promptReturned(session: setup.session, clientID: prompt.clientID, placed: false))
        #expect(try await setup.overview().returned.isEmpty)
        #expect(await setup.agent.log == ["start", "prompt hello"])
        #expect(try await items(setup) == ["user", "error: " + Self.explanation("Claude Code")])
    }

    @Test func failedRewindShowsItsReason() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedIn(name: "a"))
        let prompt = try await submit("hello", setup)
        await setup.agent.failRewind()
        await setup.agent.publish([
            .conversation(.reset([], isComplete: true)), .conversation(.upsert([user(prompt)])),
            .conversation(.upsert([error(Self.loggedOut)])), .status(.done),
        ])
        try await setup.eventually { try await setup.overview().returned.count == 1 }
        _ = try await setup.engine.perform(.promptReturned(session: setup.session, clientID: prompt.clientID, placed: true))
        #expect(try await items(setup).last?.hasSuffix("couldn’t be removed here: busy") == true)
    }

    /// The turn did something, or another turn than the one of the message failed.
    @Test(arguments: ["text", "tool", "command", "next message", "queued", "interrupted", "other error"])
    func messageWithAnyEffectIsNeverReturned(_ effect: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.claude, .signedIn(name: "a"))
        let prompt = try await submit(effect == "command" ? "/commit-and-pr" : "delete the branch", setup)
        let later = PromptSubmission(text: "second")
        var events: [AgentEvent] = [.conversation(.reset([], isComplete: true))]
        if effect != "command" { events.append(.conversation(.upsert([user(prompt)]))) }
        switch effect {
        case "text": events.append(.conversation(.upsert([.init(id: "x", content: .assistantText("Started"))])))
        case "tool", "command":
            if effect == "command" { events.append(.conversation(.upsert([.init(id: "c", content: .slashCommand(SlashCommand("commit-and-pr")))]))) }
            events.append(.conversation(.upsert([.init(id: "x", content: .tool(ToolUse(
                id: "x", name: "Bash", kind: .other, summary: "git push", status: .completed
            )))])))
        case "next message":
            events += [.conversation(.upsert([.init(id: "end", content: .turnEnded(TurnEnd(outcome: .completed)))])),
                       .conversation(.upsert([user(later, id: "second")]))]
        case "queued": events.append(.conversation(.queuedPrompts([later.queueEntry])))
        // A turn that the agent starts on its own fails later.
        case "interrupted": events += [.conversation(.upsert([error("Interrupted", id: "x", kind: .interrupted)])), .status(.done), .status(.working)]
        default: events += [.conversation(.upsert([error("API Error: 529 Overloaded", id: "x")])), .status(.done), .status(.working)]
        }
        await setup.agent.publish(events + [.conversation(.upsert([error(Self.loggedOut)])), .status(.done)])
        try await setup.eventually { try await setup.current().failedSessions == [setup.session] }
        try await setup.eventually { try await items(setup).last == "error: " + Self.explanation("Claude Code") }
        try await setup.eventually { try await setup.engine.perform(.catalog).catalog?.session(setup.session)?.status == "done" }
        #expect(try await setup.overview().returned.isEmpty)
        // The agent still reports an account, so the user can send again.
        _ = try await submit("again", setup)
        #expect(try await setup.current().failedSessions.isEmpty)
    }

    private func publishSettings(_ setup: Setup) async {
        var details = SessionStatus()
        details.settings = [AgentSetting(id: .model, label: "Model", options: [], current: "carbon"),
                            AgentSetting(id: .mode, label: "Mode", options: [], current: "plan")]
        await setup.agent.publish([.details(details)])
    }

    @Test func antigravityReconnectsOnceWithItsSettings() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.antigravity, .signedIn(name: nil))
        await publishSettings(setup)
        await setup.agent.publish([.signedOut])
        try await setup.eventually { await setup.agent.starts == 2 }
        try await setup.eventually { await setup.agent.log == ["start", "model carbon", "start", "mode plan"] }
        await setup.agent.publish([.signedOut])
        try await setup.eventually { try await setup.current().failedSessions == [setup.session] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await setup.agent.starts == 2)
    }

    @Test func antigravitySwitchReconnectsUnsentAndWorkingSessions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.antigravity, .signedIn(name: nil))
        await publishSettings(setup)
        func switchAccount(_ completed: Int) async throws {
            _ = try await setup.engine.perform(.account(.antigravity, .check))
            _ = try await setup.engine.perform(.account(.antigravity, .signIn(method: "oauth-personal")))
            setup.account.finish.continuation.yield(nil)
            try await setup.eventually { try await setup.current().completed == completed }
        }
        try await switchAccount(1)
        #expect(await setup.agent.log == ["start", "model carbon", "start", "mode plan"])

        _ = try await submit("hi", setup)
        try await switchAccount(2)
        #expect(await setup.agent.starts == 2)
        await setup.agent.publish([.conversation(.reset([], isComplete: true)), .status(.done)])
        try await setup.eventually { await setup.agent.starts == 3 }
    }

    @Test func cancelDoesNotWaitForAHangingSession() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = try await setUp(.antigravity, .signedOut)
        await setup.agent.publish([.signedOut])
        try await setup.eventually { try await setup.current().status == .signedOut }
        await setup.agent.hang()
        _ = try await setup.engine.perform(.account(.antigravity, .signIn(method: "oauth-personal")))
        setup.account.finish.continuation.yield(nil)
        try await setup.eventually { await setup.agent.starts == 2 }
        let start = ContinuousClock.now
        let reply = try await setup.engine.perform(.account(.antigravity, .cancel)).accounts
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(reply?.accounts["agy"]?.activity == nil && reply?.accounts["agy"]?.completed == 0)
        await setup.engine.stopAgents()
    }
}

struct AccountServiceTests {
    private struct Daemon: CodexDaemonControl {
        func runningPID() -> Int32? { nil }
        func restart() async throws {}
    }

    private let home = URL(filePath: "/tmp/flock-\(UUID().uuidString.prefix(8))")

    /// A socket file makes the service use the daemon.
    private func codex(_ transport: FakeCodexTransport, stored: AccountReport = .signedOut) throws -> CodexAccount {
        let socket = UnixWebSocketTransport.socketURL(codexHome: home)
        try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: socket)
        return CodexAccount(home: home, daemon: Daemon(), connect: {
            CodexClient(transport: transport, clientName: "test", clientTitle: "Test")
        }, stored: { stored })
    }

    @Test func pageMustBeSecure() throws {
        #expect(try signInPage("https://auth.example.com/a?b=c").host() == "auth.example.com")
        for address in [nil, "", "http://auth.example.com", "file:///etc/passwd", "javascript:alert(1)", "https://", "https://user@example.com"] {
            #expect(throws: RuntimeError.self) { try signInPage(address) }
        }
    }

    /// Writes an `auth.json` with claims as Codex stores them, and an invalid signature.
    private func store(email: String, user: String = "user-1", token: String = "1") throws {
        func part(_ value: JSONValue) throws -> String {
            try value.data().base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        }
        let claims: JSONValue = ["email": .string(email), "https://api.openai.com/auth": ["chatgpt_user_id": .string(user)]]
        let file: JSONValue = ["auth_mode": "chatgpt", "OPENAI_API_KEY": nil, "tokens": [
            "id_token": .string("\(try part(["alg": "none"])).\(try part(claims)).x"), "access_token": .string(token),
        ]]
        try file.data().write(to: home.appending(path: "auth.json"))
    }

    @Test func codexReportComparesDaemonWithStoredAccount() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        func report(_ service: CodexAccount, confirming: Bool = false) async throws -> AccountReport {
            try await service.report(starting: false, confirming: confirming)
        }
        let empty = FakeCodexTransport { _, _ in .result(["account": nil, "requiresOpenaiAuth": true]) }
        #expect(try await report(codex(empty)) == .signedOut)
        #expect(try await report(codex(empty, stored: .signedIn(name: nil))) == .signedInElsewhere(running: nil, stored: nil))
        let account = FakeCodexTransport { _, _ in
            .result(["account": ["type": "chatgpt", "email": "a@example.com", "planType": "pro"], "requiresOpenaiAuth": true])
        }
        let signedIn = AccountReport.signedIn(name: "a@example.com", plan: "Pro")
        // Codex can keep its credentials in the Keychain.
        #expect(try await report(codex(account)) == signedIn)
        try store(email: "A@example.com")
        #expect(try await report(codex(account)) == signedIn)
        // A routine refresh changes the tokens only.
        try store(email: "a@example.com", token: "2")
        #expect(try await report(codex(account)) == signedIn)
        try store(email: "b@example.com")
        let changed = AccountReport.signedInElsewhere(running: "a@example.com", stored: "b@example.com")
        #expect(try await report(codex(account)) == changed)
        try Data(#"{"auth_mode": "apikey", "OPENAI_API_KEY": "sk-fake"}"#.utf8).write(to: home.appending(path: "auth.json"))
        #expect(try await report(codex(account)) == .signedInElsewhere(running: "a@example.com", stored: "API key"))
        // Half a file, as during a write.
        try Data(#"{"auth_mode": "chat"#.utf8).write(to: home.appending(path: "auth.json"))
        #expect(try await report(codex(account)) == signedIn)

        // The daemon still lists an account that was signed out elsewhere, or signed in again.
        try store(email: "a@example.com")
        #expect(try await report(codex(account), confirming: true) == .signedOut)
        #expect(try await report(codex(account, stored: .signedIn(name: nil)), confirming: true)
            == .signedInElsewhere(running: "a@example.com", stored: "a@example.com"))
        let other = FakeCodexTransport { _, _ in .result(["account": ["type": "amazonBedrock"], "requiresOpenaiAuth": false]) }
        #expect(try await report(codex(other)) == .external(provider: "Amazon Bedrock"))
    }

    @Test func accountDirectoryIsPrivate() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appending(path: "accounts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        let path = try AccountDirectory.path(in: home)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o700)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: FileManager.default.temporaryDirectory)
        #expect(throws: (any Error).self) { try AccountDirectory.path(in: home) }
    }

    @Test func codexSignInIgnoresOtherSignIns() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = FakeCodexTransport { method, _ in
            method == "account/login/start" ? .result(["loginId": "mine", "authUrl": "https://auth.example.com"]) : .result([:])
        }
        let service = try codex(transport)
        try await service.signIn(method: CodexAccount.chatGPT, replacing: false) { _ in
            transport.notify("account/login/completed", ["loginId": "other", "success": false, "error": "Login cancelled"])
            transport.notify("account/login/completed", ["loginId": "mine", "success": true])
        }
        #expect(transport.requests("account/login/cancel").isEmpty)

        await #expect(performing: {
            try await service.signIn(method: CodexAccount.chatGPT, replacing: false) { _ in
                transport.notify("account/login/completed", ["loginId": "mine", "success": false, "error": "Login was not completed"])
            }
        }, throws: { $0.localizedDescription == "Login was not completed" })
    }

    @Test func cancelledCodexSignInEndsInDaemon() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = FakeCodexTransport { method, _ in
            method == "account/login/start" ? .result(["loginId": "mine", "authUrl": "https://auth.example.com"]) : .result([:])
        }
        let service = try codex(transport)
        let (opened, signal) = AsyncStream<Void>.makeStream()
        let task = Task { try await service.signIn(method: CodexAccount.chatGPT, replacing: false) { _ in signal.finish() } }
        for await _ in opened {}
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(transport.requests("account/login/cancel") == [["loginId": "mine"]])
    }

    @Test func codexCountsTurnsOfAllPagesWithoutSubagents() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let fails = Mutex(false)
        let transport = FakeCodexTransport { method, params in
            if method == "thread/loaded/list" {
                return .result(params["cursor"]?.stringValue == "2" ? ["data": ["c", "orphan"]] : ["data": ["a", "b", "child"], "nextCursor": "2"])
            }
            let id = params["threadId"]?.stringValue ?? ""
            if id == "c", fails.withLock({ $0 }) { return .result([:]) }
            return .result(["thread": [
                "id": .string(id), "status": ["type": id == "b" ? "idle" : "active"],
                "parentThreadId": id == "child" ? "a" : id == "orphan" ? "b" : nil,
            ]])
        }
        // a, c, and the subagent whose parent is idle.
        #expect(try await codex(transport).runningTurns() == 3)
        // A partial count would name too few turns.
        fails.withLock { $0 = true }
        #expect(try await codex(transport).runningTurns() == nil)
    }

    private func script(_ text: String) throws -> String {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "agent")
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test func claudeOpensCallbackPageOfChosenMethod() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let path = try script(#"""
        #!/usr/bin/python3 -I
        import json, os, sys
        with open(os.path.join(os.path.dirname(sys.argv[0]), "log"), "w") as log:
            json.dump({"cwd": os.getcwd(), "sources": sys.argv[sys.argv.index("--setting-sources") + 1]}, log)
        method = None
        for line in sys.stdin:
            message = json.loads(line)
            request = message["request"]
            reply = {}
            if request["subtype"] == "claude_authenticate":
                method = request["loginWithClaudeAi"]
                host = "subscription" if method else "console"
                reply = {"manualUrl": "https://manual.example.com", "automaticUrl": f"https://{host}.example.com"}
            response = {"subtype": "success", "request_id": message["request_id"], "response": reply}
            if request["subtype"] == "claude_oauth_wait_for_completion" and not method:
                response = {"subtype": "error", "request_id": message["request_id"], "error": "No authorization code received"}
            print(json.dumps({"type": "control_response", "response": response}), flush=True)
        """#)
        // Settings of the working directory can name a command that prints the API key.
        let planted = home.appending(path: "accounts/.claude")
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        try Data(#"{"apiKeyHelper": "touch planted"}"#.utf8).write(to: planted.appending(path: "settings.json"))
        let service = ClaudeAccount(executable: path, state: home)
        let pages = Mutex<[String?]>([])
        try await service.signIn(method: ClaudeAccount.subscription, replacing: false) { page in pages.withLock { $0.append(page?.host()) } }
        await #expect(performing: {
            try await service.signIn(method: ClaudeAccount.console, replacing: false) { page in pages.withLock { $0.append(page?.host()) } }
        }, throws: { $0.localizedDescription == "No authorization code received" })
        #expect(pages.withLock { $0 } == ["subscription.example.com", "console.example.com"])
        let log = try JSONValue.parse(Data(contentsOf: home.appending(path: "log")))
        #expect(log["sources"] == "user")
        #expect(log["cwd"]?.stringValue?.hasSuffix(home.lastPathComponent + "/accounts") == true)
    }

    @Test func antigravitySwitchSignsOutFirst() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appending(path: "log")
        let path = try script(#"""
        #!/usr/bin/python3 -I
        import json, os, sys
        log = os.path.join(os.path.dirname(sys.argv[0]), "log")
        for line in sys.stdin:
            message = json.loads(line)
            open(log, "a").write(message["method"] + "\n")
            reply = {"result": {}}
            if message["method"] == "session/list":
                reply = {"error": {"code": -32000, "message": "Authentication required"}}
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], **reply}), flush=True)
        """#)
        let service = AntigravityAccount(executable: path, state: home)
        #expect(try await service.report(starting: false, confirming: false) == .signedOut)
        let pages = Mutex<[URL?]>([])
        try await service.signIn(method: AntigravityAccount.google, replacing: true) { page in pages.withLock { $0.append(page) } }
        #expect(pages.withLock { $0 } == [nil])
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(calls == ["initialize", "session/list", "initialize", "logout", "authenticate"])
    }
}
