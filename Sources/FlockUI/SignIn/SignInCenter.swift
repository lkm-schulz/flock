import AgentKit
import AppKit
import HerdrKit
import Observation
import SwiftUI

/// Reads and changes the accounts of the agents, which every session of an agent shares.
@MainActor
package protocol AccountControl {
    /// Accounts as known now. `watching` lists the agents whose account shows, which are checked more often.
    func accounts(watching: [AgentKind]) async throws -> AccountOverview
    func perform(_ action: AccountAction, on agent: AgentKind) async throws -> AccountOverview
    /// Whether the prompt field took `prompt`; `AccountOverview.returned` drops the message either way.
    func confirm(_ prompt: ReturnedPrompt, placed: Bool) async throws
}

/// Accounts of all agents and the sign-in window, at most one in the app.
///
/// Contract:
/// - Only an action of the user opens the window, never a report of an agent.
/// - The step passed to `open` runs once, after a sign-in or restart that the user started in that window. The step is
///   dropped when the user cancels or closes the window, when another request replaces the window, and when the agent is
///   signed in some other way.
/// - A page opens in the browser once per sign-in, and only over https.
@MainActor @Observable
package final class SignInCenter {
    package struct Agent: Identifiable {
        package let id: AgentKind
        let name: String
        let symbol: String
        let tint: Color
        let prompt: SignInPrompt

        package init(id: AgentKind, name: String, symbol: String, tint: Color, prompt: SignInPrompt) {
            self.id = id
            self.name = name
            self.symbol = symbol
            self.tint = tint
            self.prompt = prompt
        }
    }

    struct Request: Equatable {
        let agent: AgentKind
        let host: UUID?
        let switching: Bool
        var completed: Int
        /// The problem of an earlier window doesn't show again.
        var attempted = false
        /// A sign-in or restart that started in this window has no result yet.
        var running = false
        /// The agent needed a sign-in or restart while the window was open.
        var wasBlocked: Bool
    }

    enum Step: Equatable { case choice, waiting, restart, restarting }

    package private(set) var accounts: [AgentKind: AgentAccount] = [:]
    private(set) var request: Request?
    /// Actions without a reply yet.
    private(set) var pending: [AgentKind: AccountAction] = [:]
    /// Why the last action got no result.
    private(set) var errors: [AgentKind: String] = [:]
    /// Why the accounts are not up to date.
    private(set) var updateProblem: String?

    let agents: [Agent]
    @ObservationIgnored private let control: any AccountControl
    @ObservationIgnored private let openPage: @MainActor (URL) -> Void
    @ObservationIgnored private var held = HeldAction<@MainActor () -> Void>()
    @ObservationIgnored private var watched: [UUID: AgentKind] = [:]
    @ObservationIgnored private var hosts: [Host] = []
    /// Whether the prompt field took a returned message, by client ID.
    @ObservationIgnored private var placed: [String: Bool] = [:]
    @ObservationIgnored private var confirming: Set<String> = []
    /// Grows with every action, so that a reply to an earlier question never hides its result.
    @ObservationIgnored private var revision = 0
    /// The last action of each agent except checks.
    @ObservationIgnored private var latest: [AgentKind: Int] = [:]

    private struct Host {
        let id: UUID
        weak var window: NSWindow?
    }

    package init(agents: [Agent], control: any AccountControl,
                 openPage: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.agents = agents
        self.control = control
        self.openPage = openPage
    }

    func agent(_ kind: AgentKind) -> Agent? { agents.first { $0.id == kind } }

    package func account(_ kind: AgentKind) -> AgentAccount { accounts[kind] ?? AgentAccount() }

    /// Sessions whose last turn failed for lack of a sign-in.
    var failedPanes: Set<PaneID> { Set(accounts.values.flatMap(\.failedSessions).map(PaneID.init(rawValue:))) }

    // MARK: Updates

    /// Follows the accounts. `place` puts a returned message into the prompt field of its pane, or returns false.
    func run(place: @escaping @MainActor (PaneID, PromptSubmission) -> Bool) async {
        while !Task.isCancelled {
            await refresh(place: place)
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func refresh(place: @MainActor (PaneID, PromptSubmission) -> Bool) async {
        let before = revision
        let watching = Array(Set(watched.values).union(request.map { [$0.agent] } ?? []))
        let overview: AccountOverview
        do { overview = try await control.accounts(watching: watching) }
        catch {
            updateProblem = "Couldn’t update the account: \(error.localizedDescription)"
            return
        }
        if updateProblem != nil { updateProblem = nil }
        for prompt in overview.returned { take(prompt, place: place) }
        if before == revision { receive(overview) }
    }

    private func take(_ message: ReturnedPrompt, place: @MainActor (PaneID, PromptSubmission) -> Bool) {
        let id = message.prompt.clientID
        // The service lists the message again until the confirmation arrives.
        let taken = placed[id] ?? place(PaneID(rawValue: message.session), message.prompt)
        placed[id] = taken
        guard confirming.insert(id).inserted else { return }
        Task {
            defer { confirming.remove(id) }
            // The next update repeats a confirmation that got lost.
            try? await control.confirm(message, placed: taken)
        }
    }

    private func receive(_ overview: AccountOverview) {
        let next = Dictionary(uniqueKeysWithValues: overview.accounts.map { (AgentKind(rawValue: $0.key), $0.value) })
        if accounts != next { accounts = next }
        updateRequest()
    }

    private func updateRequest() {
        guard var next = request, pending[next.agent] == nil else { return }
        let account = account(next.agent)
        guard account.activity == nil else { return }
        let succeeded = account.completed > next.completed, started = next.running
        next.completed = account.completed
        next.running = false
        if succeeded && !account.isBlocked && (started || next.switching) {
            close()?()
        } else if succeeded || next.wasBlocked, account.status == .signedIn {
            // Signed in outside this window: the message stays in the prompt field.
            _ = close()
        } else {
            next.wasBlocked = next.wasBlocked || account.isBlocked
            if next != request { request = next }
        }
    }

    /// Closes the window. The held step is only valid when a sign-in or restart from this window succeeded.
    private func close() -> (@MainActor () -> Void)? {
        request = nil
        return held.take()
    }

    // MARK: Window

    func attach(_ window: NSWindow, as id: UUID) {
        hosts.removeAll { $0.id == id || $0.window == nil }
        hosts.append(Host(id: id, window: window))
    }

    func detach(_ id: UUID) {
        hosts.removeAll { $0.id == id }
        if request?.host == id { decline() }
    }

    /// The window the user works in. A sheet with its own host comes before the window below.
    package var activeHost: UUID? {
        let open = hosts.filter { $0.window != nil }, key = NSApp?.keyWindow
        let host = open.last { $0.window === key } ?? open.last { $0.window === key?.sheetParent }
            ?? open.last { $0.window === NSApp?.mainWindow } ?? open.last
        return host?.id
    }

    /// `host` is the window of the action that needs the sign-in; nil takes the key window.
    package func open(_ agent: AgentKind, in host: UUID? = nil, switching: Bool = false, then resume: (@MainActor () -> Void)? = nil) {
        guard self.agent(agent) != nil else { return }
        held = HeldAction(resume)
        let account = account(agent)
        request = Request(agent: agent, host: host ?? activeHost, switching: switching, completed: account.completed, wasBlocked: account.isBlocked)
        // The user may have signed in elsewhere since the last check.
        if !switching, account.activity == nil { Task { await perform(.check, on: agent) } }
    }

    /// Runs `step`. When the agent refuses the step for lack of a sign-in, the window opens, and the step runs again
    /// after the sign-in.
    package func attempt(_ step: @escaping @MainActor () async throws -> Void, failed: @escaping @MainActor (any Error) -> Void) async {
        let host = activeHost
        do { try await step() }
        catch let required as SignInRequired where agent(required.kind) != nil {
            open(required.kind, in: host) { Task { await self.attempt(step, failed: failed) } }
        } catch { failed(error) }
    }

    /// Not Now, or the window closed: the message stays in the prompt field, and a sign-in from this window ends.
    func decline() {
        guard let request else { return }
        let waiting = step == .waiting && request.running
        _ = close()
        if waiting { Task { await perform(.cancel, on: request.agent) } }
    }

    /// Ends the sign-in and closes the window at once, whether or not the agent reacts.
    func cancel() {
        guard let agent = request?.agent else { return }
        _ = close()
        Task { await perform(.cancel, on: agent) }
    }

    var step: Step {
        guard let request else { return .choice }
        let account = account(request.agent)
        if account.activity == .restarting || pending[request.agent] == .restart { return .restarting }
        if account.activity == .signingIn { return .waiting }
        if case .signIn = pending[request.agent] { return .waiting }
        return account.status == .restartRequired && !request.switching ? .restart : .choice
    }

    /// Why the last attempt of this window failed.
    var problem: String? {
        guard let request, request.attempted, step == .choice || step == .restart else { return nil }
        return errors[request.agent] ?? account(request.agent).problem
    }

    func signIn(method: String) { start(.signIn(method: method)) }

    func restart() { start(.restart) }

    private func start(_ action: AccountAction) {
        guard let agent = request?.agent, pending[agent] == nil else { return }
        request?.attempted = true
        request?.running = true
        Task { await perform(action, on: agent) }
    }

    // MARK: Actions

    package func perform(_ action: AccountAction, on agent: AgentKind) async {
        revision += 1
        let current = revision
        errors[agent] = nil
        if action != .check {
            pending[agent] = action
            latest[agent] = current
        }
        do {
            let overview = try await control.perform(action, on: agent)
            let isLatest = latest[agent] == current
            if isLatest { pending[agent] = nil }
            if case .signIn = action {
                guard isLatest else {
                    // The cancellation can reach the service before the sign-in does.
                    if overview.accounts[agent.rawValue]?.activity == .signingIn, pending[agent] == nil { await perform(.cancel, on: agent) }
                    return
                }
                if let page = overview.page {
                    if page.scheme?.lowercased() == "https" { openPage(page) }
                    else { errors[agent] = "The agent returned no valid sign-in page" }
                }
            }
            if current == revision { receive(overview) }
        } catch {
            if action != .check {
                guard latest[agent] == current else { return }
                pending[agent] = nil
                if request?.agent == agent { request?.running = false }
            }
            errors[agent] = error.localizedDescription
        }
    }

    package func watch(_ agent: AgentKind, as id: UUID) { watched[id] = agent }
    package func unwatch(_ id: UUID) { watched[id] = nil }
}
