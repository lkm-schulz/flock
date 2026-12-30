import AgentKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing
import TestSupport

@MainActor private final class FakeControl: AccountControl {
    var overview: AccountOverview
    var actions: [AccountAction] = []
    var confirmed: [String: Bool] = [:]
    /// Reply to the next cancellation, for a sign-in that had completed before.
    var afterCancel: AgentAccount?
    /// Holds the reply to a sign-in until the stream ends.
    var hold: AsyncStream<Void>?
    var page: URL?
    var failsConfirm = false

    init(_ account: AgentAccount) { overview = AccountOverview(accounts: ["codex": account]) }

    func accounts(watching: [AgentKind]) -> AccountOverview { overview }
    func perform(_ action: AccountAction, on agent: AgentKind) async -> AccountOverview {
        actions.append(action)
        if case .signIn = action, let hold { for await _ in hold {} }
        if action == .cancel, let afterCancel { overview.accounts["codex"] = afterCancel }
        var reply = overview
        if case .signIn = action { reply.page = page }
        return reply
    }
    func confirm(_ prompt: ReturnedPrompt, placed: Bool) throws {
        if failsConfirm { throw AgentError.unavailable("No service") }
        confirmed[prompt.prompt.clientID] = placed
    }
}

@MainActor struct SignInCenterTests {
    private static let prompt = SignInPrompt(message: "Sign in", methods: [.init(id: "m", title: "Method")], waiting: "Waiting")

    private func center(_ control: FakeControl, open: @escaping @MainActor (URL) -> Void = { _ in }) -> SignInCenter {
        SignInCenter(agents: [.init(id: .codex, name: "Codex", symbol: "circle", tint: .blue, prompt: Self.prompt)],
                     control: control, openPage: open)
    }

    private func signedIn(completed: Int = 0) -> AgentAccount {
        var account = AgentAccount(status: .signedIn)
        account.completed = completed
        return account
    }

    /// Runs the tasks the center started.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(20)) }

    /// Opens the window for a held step and starts the sign-in or restart.
    private func start(_ center: SignInCenter, _ control: FakeControl, held: @escaping @MainActor () -> Void) async throws {
        await center.refresh { _, _ in false }
        center.open(.codex, then: held)
        try await settle()
        let restart = center.step == .restart
        if restart { center.restart() } else { center.signIn(method: "m") }
        control.overview.accounts["codex"]?.activity = restart ? .restarting : .signingIn
        try await settle()
        #expect(center.step == (restart ? .restarting : .waiting))
    }

    @Test(arguments: [AgentAccount.Status.signedOut, .restartRequired])
    func heldStepRunsOnceAfterSignInFromTheWindow(_ status: AgentAccount.Status) async throws {
        let control = FakeControl(AgentAccount(status: status)), center = center(control)
        var sent = 0
        try await start(center, control) { sent += 1 }
        #expect(sent == 0 && center.request != nil)
        control.overview.accounts["codex"] = signedIn(completed: 1)
        for _ in 0 ..< 3 { await center.refresh { _, _ in false } }
        #expect(sent == 1 && center.request == nil)
    }

    @Test func signInOutsideTheWindowNeverRunsTheHeldStep() async throws {
        let control = FakeControl(AgentAccount(status: .signedOut)), center = center(control)
        await center.refresh { _, _ in false }
        var sent = 0
        for completed in [0, 1] {
            control.overview.accounts["codex"] = AgentAccount(status: .signedOut)
            await center.refresh { _, _ in false }
            center.open(.codex) { sent += 1 }
            control.overview.accounts["codex"] = signedIn(completed: completed)
            await center.refresh { _, _ in false }
            #expect(sent == 0 && center.request == nil)
        }
        // The sign-in from the window failed, and the user signed in elsewhere.
        control.overview.accounts["codex"] = AgentAccount(status: .signedOut)
        try await start(center, control) { sent += 1 }
        control.overview.accounts["codex"]?.activity = nil
        control.overview.accounts["codex"]?.problem = "Rejected"
        await center.refresh { _, _ in false }
        #expect(center.problem == "Rejected" && center.step == .choice)
        control.overview.accounts["codex"] = signedIn()
        await center.refresh { _, _ in false }
        #expect(sent == 0 && center.request == nil)
    }

    /// The sign-in can complete while the user cancels.
    @Test(arguments: [false, true]) func cancelNeverRunsTheHeldStep(_ closes: Bool) async throws {
        let control = FakeControl(AgentAccount(status: .signedOut)), center = center(control)
        control.afterCancel = signedIn(completed: 1)
        var sent = 0
        try await start(center, control) { sent += 1 }
        if closes { center.decline() } else { center.cancel() }
        #expect(center.request == nil)
        try await settle()
        await center.refresh { _, _ in false }
        #expect(sent == 0 && control.actions.last == .cancel)
    }

    @Test func canceledSignInOpensNoPage() async throws {
        let control = FakeControl(AgentAccount(status: .signedOut))
        control.page = URL(string: "https://example.com")
        let (hold, release) = AsyncStream<Void>.makeStream()
        control.hold = hold
        var pages = 0
        let center = center(control) { _ in pages += 1 }
        center.open(.codex)
        center.signIn(method: "m")
        try await settle()
        center.cancel()
        try await settle()
        #expect(control.actions.last == .cancel)
        control.overview.accounts["codex"]?.activity = .signingIn
        release.finish()
        try await settle()
        #expect(pages == 0)
        // The first cancellation came before the service knew the sign-in.
        #expect(control.actions.filter { $0 == .cancel }.count == 2)
    }

    @Test func declinedOrReplacedStepNeverRuns() async throws {
        let control = FakeControl(AgentAccount(status: .signedOut)), center = center(control)
        await center.refresh { _, _ in false }
        var sent: [String] = []
        center.open(.codex) { sent.append("first") }
        center.decline()
        #expect(!control.actions.contains(.cancel))
        center.open(.codex) { sent.append("second") }
        try await start(center, control) { sent.append("third") }
        control.overview.accounts["codex"] = signedIn(completed: 1)
        await center.refresh { _, _ in false }
        #expect(sent == ["third"])
    }

    @Test func switchingWaitsForCompletedSignIn() async {
        let control = FakeControl(signedIn(completed: 1)), center = center(control)
        await center.refresh { _, _ in false }
        center.open(.codex, switching: true)
        await center.refresh { _, _ in false }
        #expect(center.request != nil && center.step == .choice)
        control.overview.accounts["codex"] = signedIn(completed: 2)
        await center.refresh { _, _ in false }
        #expect(center.request == nil)
    }

    /// The agent reports an account that the service refuses.
    @Test func windowStaysOpenWhileTheAgentReportsAnAccount() async throws {
        let control = FakeControl(signedIn()), center = center(control)
        await center.refresh { _, _ in false }
        center.open(.codex)
        try await settle()
        await center.refresh { _, _ in false }
        #expect(center.request != nil && center.step == .choice)
    }

    @Test func restartThatChangedNothingKeepsTheStepForTheSignIn() async throws {
        let control = FakeControl(AgentAccount(status: .restartRequired)), center = center(control)
        var sent = 0
        try await start(center, control) { sent += 1 }
        var account = AgentAccount(status: .signedOut)
        account.completed = 1
        control.overview.accounts["codex"] = account
        await center.refresh { _, _ in false }
        #expect(sent == 0 && center.step == .choice)
        center.signIn(method: "m")
        control.overview.accounts["codex"]?.activity = .signingIn
        try await settle()
        control.overview.accounts["codex"] = signedIn(completed: 2)
        await center.refresh { _, _ in false }
        #expect(sent == 1)
    }

    @Test func refusedStepOpensTheWindowAndOtherErrorsShow() async throws {
        let control = FakeControl(AgentAccount(status: .signedOut)), center = center(control)
        var failures: [String] = [], runs = 0
        await center.attempt { throw AgentError.unavailable("No service") } failed: { failures.append($0.localizedDescription) }
        #expect(failures.count == 1 && center.request == nil)
        await center.attempt {
            runs += 1
            if runs == 1 { throw SignInRequired(kind: .codex, agent: "Codex", restart: false) }
        } failed: { failures.append($0.localizedDescription) }
        #expect(failures.count == 1 && runs == 1 && center.request?.agent == .codex)
        try await settle()
        center.signIn(method: "m")
        control.overview.accounts["codex"]?.activity = .signingIn
        try await settle()
        control.overview.accounts["codex"] = signedIn(completed: 1)
        await center.refresh { _, _ in false }
        try await settle()
        #expect(runs == 2 && failures.count == 1)
    }

    @Test func pageOpensOnceAndOnlyOverHTTPS() async {
        let control = FakeControl(AgentAccount(status: .signedOut))
        var pages: [URL] = []
        let center = center(control) { pages.append($0) }
        control.page = URL(string: "http://example.com")
        await center.perform(.signIn(method: "m"), on: .codex)
        #expect(pages.isEmpty && center.errors[.codex] != nil)
        control.page = URL(string: "HTTPS://example.com")
        await center.perform(.signIn(method: "m"), on: .codex)
        await center.refresh { _, _ in false }
        #expect(pages.count == 1 && center.errors[.codex] == nil)
    }

    @Test(arguments: [false, true]) func returnedMessageIsOfferedOnce(_ taken: Bool) async throws {
        let control = FakeControl(AgentAccount(status: .signedOut)), center = center(control)
        let message = ReturnedPrompt(session: "s", prompt: PromptSubmission(text: "hello"))
        control.overview.returned = [message]
        control.failsConfirm = true
        var offered: [String] = []
        for _ in 0 ..< 3 {
            await center.refresh { pane, prompt in
                offered.append(pane.rawValue + prompt.text)
                return taken
            }
            try await settle()
        }
        #expect(offered == ["shello"])
        control.failsConfirm = false
        await center.refresh { _, _ in
            Issue.record("Offered twice")
            return false
        }
        try await settle()
        #expect(control.confirmed == [message.prompt.clientID: taken])
        // Only the user opens the window.
        #expect(center.request == nil)
    }

    @Test func returnedMessageNeverTouchesAnotherDraft() throws {
        let drafts = PromptDrafts()
        drafts["p"].text = "typed since"
        #expect(!drafts.putBack("hello", [], in: "p"))
        #expect(drafts["p"].text == "typed since")
        #expect(drafts.putBack("hello", [], in: "q"))
        #expect(drafts["q"].text == "hello")

        // The draft on disk has no pane yet.
        let store = InMemoryDraftStore(records: [DraftRecord(pane: "p", text: "stored")])
        let restored = PromptDrafts(store: store)
        restored.load()
        #expect(!restored.putBack("hello", [], in: "p"))
        restored.sessionChanged(panes: ["p": "p"])
        #expect(!restored.putBack("hello", [], in: "p"))
        #expect(restored["p"].text == "stored")
    }
}
