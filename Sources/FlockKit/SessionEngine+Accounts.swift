import AgentKit
import Foundation

/// Account of one agent as the engine tracks it.
struct AccountRecord {
    var state = AccountState()
    var activity: AgentAccount.Activity?
    var problem: String?
    /// The last check, successful or not, and the failures since the last successful one.
    var attempted: ContinuousClock.Instant?
    var failures = 0
    var checkProblem: String?
    var completed = 0
    /// Turns in the shared process of the agent, counted while a restart is due; nil when unknown.
    var runningTurns: Int?
    var task: Task<Void, Never>?
    var refresh: Task<Void, Never>?
    /// Changes with every sign-in, sign-out, and restart, so that an older report never overwrites the result.
    var epoch = UUID()
}

/// Returns when `work` is done, `limit` has passed, or the caller is canceled. `work` goes on either way.
func wait(atMost limit: Duration, for work: @escaping @Sendable () async -> Void) async {
    let (done, signal) = AsyncStream<Void>.makeStream()
    Task {
        await work()
        signal.finish()
    }
    let timer = Task {
        try? await Task.sleep(for: limit)
        signal.finish()
    }
    defer { timer.cancel() }
    for await _ in done {}
}

// MARK: Status

extension SessionEngine {
    private func openSessions(_ provider: Provider) -> [Catalog.Session] {
        state.openWorkspaces.flatMap(\.sessions).filter { $0.archived != true && $0.handoffTerminalID == nil && $0.provider == provider.rawValue }
    }

    /// Accounts as known now. Starts due checks without waiting for them; `watching` names the agents whose account shows.
    func accountOverview(watching: [Provider]) -> AccountOverview {
        for provider in Provider.agents where watching.contains(provider) || !openSessions(provider).isEmpty {
            let current = record(provider)
            var interval: Duration
            if watching.contains(provider) { interval = .seconds(provider == .antigravity ? 10 : 3) }
            else if current.state.isBlocked { interval = .seconds(provider == .antigravity ? 30 : 10) }
            // A check of Antigravity starts a server. Its sessions report a missing sign-in themselves.
            else if provider == .antigravity, current.state.checked != nil { continue }
            else { interval = .seconds(60) }
            interval = min(interval * (1 << min(current.failures, 7)), .seconds(300))
            if let attempted = current.attempted, attempted.duration(to: .now) < interval { continue }
            Task { await refreshAccount(provider) }
        }
        return AccountOverview(
            accounts: Dictionary(uniqueKeysWithValues: Provider.agents.map { ($0.kind.rawValue, account($0)) }),
            returned: returnedPrompts.map { ReturnedPrompt(session: $0.key, prompt: $0.value) }
        )
    }

    private func account(_ provider: Provider) -> AgentAccount {
        let record = record(provider)
        var account = AgentAccount(status: record.state.status)
        switch record.state.report {
        case let .signedIn(name, plan, _): (account.name, account.plan) = (name, plan)
        case .external(let source): account.provider = source
        case .signedInElsewhere(let running, _): account.name = running
        case .signedOut, nil: break
        }
        let open = openSessions(provider)
        account.activity = record.activity
        account.problem = record.problem
        account.checkProblem = record.checkProblem
        account.completed = record.completed
        account.failedSessions = record.state.failed
        account.sessions = open.count { $0.status != "disconnected" || record.state.failed.contains($0.id) }
        account.runningTurns = record.runningTurns.map { max($0, open.count { ["working", "blocked"].contains($0.status) }) }
        return account
    }

    private func record(_ provider: Provider) -> AccountRecord { accounts[provider] ?? AccountRecord() }

    private func change<T>(_ provider: Provider, _ body: (inout AccountRecord) -> T) -> T {
        body(&accounts[provider, default: AccountRecord()])
    }

    /// `starting` also starts the shared process of the agent for an exact answer.
    private func refreshAccount(_ provider: Provider, starting: Bool = false) async {
        if let running = record(provider).refresh {
            await running.value
            if !starting { return }
        }
        guard record(provider).activity == nil, let service = accountService(provider),
              provider != .codex || !suspension.isSuspended(.codex) else { return }
        let task = Task { await readAccount(provider, from: service, starting: starting) }
        change(provider) { $0.refresh = task }
        await task.value
        change(provider) { if $0.refresh == task { $0.refresh = nil } }
    }

    private func readAccount(_ provider: Provider, from service: any AccountService, starting: Bool) async {
        let epoch = record(provider).epoch
        let report: AccountReport
        do {
            report = try await service.report(starting: starting, confirming: record(provider).state.outdated)
        } catch {
            guard record(provider).epoch == epoch else { return }
            // A failed check proves nothing. The last known state stays.
            change(provider) {
                $0.attempted = .now
                $0.failures += 1
                $0.checkProblem = "Couldn’t check the account: \(error.localizedDescription)"
            }
            return
        }
        guard record(provider).epoch == epoch else { return }
        change(provider) {
            $0.attempted = .now
            $0.failures = 0
            $0.checkProblem = nil
            $0.state.receive(report)
        }
        let state = record(provider).state
        if state.status == .restartRequired {
            let turns = await service.runningTurns()
            change(provider) { $0.runningTurns = turns }
        } else {
            change(provider) { $0.runningTurns = nil }
        }
        // Antigravity ends a session that lost its sign-in. A new process has one, so the session gets a new process, once.
        if provider == .antigravity, state.status == .signedIn, !state.recovering {
            let lost = signedOutSessions
            guard !lost.isEmpty else { return }
            change(provider) { $0.state.restart() }
            await reconnect(lost)
        }
    }

    private var signedOutSessions: [String] {
        openSessions(.antigravity).filter { session in
            session.status == "disconnected" && sessions[session.id]?.lostSignIn == true
        }.map(\.id)
    }

    func requireAccount(for id: String) async throws {
        guard let session = state.session(id), let provider = session.provider.flatMap(Provider.init) else { return }
        try await requireAccount(provider, in: session.directory)
    }

    /// The only gate for a request to an agent. Throws when the agent reports that it is signed out, or once when it
    /// needs a restart. An unknown account or a failed check never stops a request.
    ///
    /// `starting` marks a new session, which can't report a missing sign-in before it opens.
    func requireAccount(_ provider: Provider, in directory: String?, starting: Bool = false) async throws {
        guard let service = accountService(provider) else { return }
        let start = ContinuousClock.now, before = record(provider)
        let recent = before.attempted.map { $0.duration(to: start) < .seconds(10) } ?? false
        // A check of Antigravity starts a server. Its running sessions report a missing sign-in themselves.
        if before.state.isBlocked || (!recent && (starting || provider != .antigravity)) {
            await wait(atMost: .seconds(provider == .antigravity ? 8 : 3)) { await self.refreshAccount(provider) }
        }
        let current = record(provider)
        // The user may have signed in since the last report. No check runs during a sign-in.
        if before.state.isBlocked, current.activity == nil, current.state.checked.map({ $0 < start }) ?? true { return }
        guard current.state.isBlocked else { return }
        if current.state.status == .signedOut, let directory {
            // Claude auth status can run a project apiKeyHelper. Let startup ask for trust first.
            guard let checkedDirectory = try? launchDirectory(directory, provider: provider) else { return }
            let signedOut = try? await withDeadline(.seconds(3), "Account check timed out") {
                try await service.isSignedOut(in: checkedDirectory)
            }
            guard signedOut == true else { return }
        }
        guard change(provider, { $0.state.refuses() }) || current.activity != nil else { return }
        throw SignInRequired(kind: provider.kind, agent: provider.name, restart: current.state.status == .restartRequired)
    }
}

// MARK: Turn Failures

extension SessionEngine {
    /// Explains the error of a turn that fails now for lack of a sign-in. Errors in a loaded history stay as they are.
    func screeningSignIn(_ event: AgentEvent, for id: String) -> AgentEvent {
        guard let provider = state.session(id)?.provider.flatMap(Provider.init) else { return event }
        switch event {
        case .signedOut:
            sessions[id]?.lostSignIn = true
            if fail(.refused, provider: provider, session: id), sessions[id]?.unanswered != nil || state.session(id)?.turn == .running {
                let item = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: SignInFailure.explanation(provider))
                applyAgentEvent(.conversation(.upsert([item])), for: id)
            }
            return event
        case .conversation(.upsert(let items)):
            return .conversation(.upsert(items.map { screened($0, provider: provider, session: id) }))
        case .conversation(.reset(let items, let complete)):
            guard let explained = explainedFailures[id] else { return event }
            return .conversation(.reset(items.map { item in
                explained.contains(item.id) ? Self.explaining(item, provider) : item
            }, isComplete: complete))
        default: return event
        }
    }

    private func screened(_ item: ConversationItem, provider: Provider, session id: String) -> ConversationItem {
        switch item.content {
        case .notice(let notice):
            if explainedFailures[id]?.contains(item.id) == true { return Self.explaining(item, provider) }
            let known = sessions[id]?.chat.conversation?.items.first { $0.id == item.id }?.content == item.content
            if !known, sessions[id]?.chat.status != "connecting", let failure = SignInFailure(provider, notice: notice),
               fail(failure, provider: provider, session: id) {
                explainRetries(provider, session: id)
                explainedFailures[id, default: []].insert(item.id)
                return Self.explaining(item, provider)
            }
            if [.apiError, .interrupted].contains(notice.kind), sessions[id]?.signInFailed != true { sessions[id]?.unanswered = nil }
        case .turnEnded(let end):
            if sessions[id]?.signInFailed != true { sessions[id]?.unanswered = nil }
            if end.outcome == .completed, accounts[provider] != nil { change(provider) { $0.state.succeed(in: id) } }
        default: break
        }
        return item
    }

    private static func explaining(_ item: ConversationItem, _ provider: Provider) -> ConversationItem {
        var item = item
        item.content = SignInFailure.explanation(provider)
        return item
    }

    /// Codex shows every attempt with the raw error, some under another ID than the final error.
    private func explainRetries(_ provider: Provider, session id: String) {
        let items = sessions[id]?.chat.conversation?.items ?? []
        let turn = items.lastIndex { if case .userPrompt = $0.content { true } else { false } } ?? 0
        let retries = items[min(turn, items.count)...].filter { item in
            guard case .notice(let notice) = item.content, notice.kind == .warning else { return false }
            return SignInFailure(provider, message: notice.text) != nil
        }
        if !retries.isEmpty { applyAgentEvent(.conversation(.remove(Set(retries.map(\.id)))), for: id) }
    }

    private func fail(_ failure: SignInFailure, provider: Provider, session id: String) -> Bool {
        guard accountService(provider) != nil, change(provider, { $0.state.fail(failure, in: id) }) else { return false }
        sessions[id]?.signInFailed = true
        Task { await refreshAccount(provider) }
        return true
    }

    /// The user sends `prompt`, or adds to the running turn when nil.
    func retryAccount(for id: String, with prompt: PromptSubmission?) {
        guard let provider = state.session(id)?.provider.flatMap(Provider.init) else { return }
        returnedPrompts[id] = nil
        if accounts[provider] != nil { change(provider) { $0.state.retry(in: id) } }
        guard let prompt else { return }
        sessions[id]?.unanswered = prompt
        sessions[id]?.signInFailed = false
    }

    /// Offers the message of a turn that failed without any output to the prompt field, once the turn is over.
    func returnUnansweredPrompt(_ id: String) {
        guard sessions[id]?.signInFailed == true, let session = state.session(id),
              !["connecting", "working", "blocked"].contains(session.status) else { return }
        sessions[id]?.signInFailed = false
        guard let prompt = sessions[id]?.unanswered else { return }
        sessions[id]?.unanswered = nil
        if fruitlessPrompt(prompt.clientID, in: id) != nil { returnedPrompts[id] = prompt }
    }

    /// ID of the message, if nothing but notices follows it: no text, no tool call, no command, and no other message.
    private func fruitlessPrompt(_ clientID: String, in id: String) -> String? {
        guard let conversation = sessions[id]?.chat.conversation, conversation.queuedPrompts.isEmpty else { return nil }
        let sent = conversation.items.lastIndex { item in
            if case .userPrompt(let user) = item.content { user.clientID == clientID } else { false }
        }
        guard let sent else { return nil }
        let fruitless = conversation.items[(sent + 1)...].allSatisfy { item in
            switch item.content {
            case .notice(let notice): [.apiError, .warning, .info].contains(notice.kind)
            case .turnEnded: true
            case .assistantText(let text): text.isEmpty
            default: false
            }
        }
        return fruitless ? conversation.items[sent].id : nil
    }

    /// Once the prompt field holds the message, the conversation gives it up where the agent can rewind.
    func confirmReturn(of clientID: String, in id: String, placed: Bool) async {
        guard returnedPrompts[id]?.clientID == clientID else { return }
        returnedPrompts[id] = nil
        guard placed, let item = fruitlessPrompt(clientID, in: id),
              state.session(id)?.provider.flatMap(Provider.init)?.capabilities.contains(.rewind) == true,
              sending.insert(id).inserted else { return }
        defer { sending.remove(id) }
        do { _ = try await connected(id).perform(.rewind(item)) }
        catch {
            let text = "The message is back in the prompt field, but couldn’t be removed here: \(error.localizedDescription)"
            let notice = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: .notice(Notice(kind: .warning, text: text)))
            applyAgentEvent(.conversation(.upsert([notice])), for: id)
        }
    }
}

// MARK: Reconnecting

extension SessionEngine {
    /// Replaces the processes of the sessions. Returns once the sessions can take a message, but doesn't wait for one
    /// that hangs.
    private func reconnect(_ ids: [String]) async {
        await wait(atMost: .seconds(20)) {
            await withTaskGroup(of: Void.self) { group in
                for id in ids { group.addTask { await self.reconnect(id) } }
            }
        }
    }

    private func reconnect(_ id: String) async {
        guard state.session(id)?.handoffTerminalID == nil, transitioning.insert(id).inserted else { return }
        // Held until the settings are restored: an earlier message would run with the default model and mode.
        defer { transitioning.remove(id) }
        reconnectsWhenIdle.remove(id)
        let details = sessions[id]?.chat.details
        await disconnect(id, awaitingExit: true)
        guard let session = state.session(id), session.archived != true else { return }
        // A Codex thread keeps its settings from the first message on.
        let kept = session.provider == Provider.codex.rawValue && session.hasSent != false
        do {
            try start(session, restoring: kept ? [] : details?.settings ?? [])
            // A failed start must not lose the settings.
            if let details { applyAgentEvent(.details(details), for: id) }
            await sessions[id]?.connection?.startup?.value
        } catch { applyAgentEvent(.failure(error.localizedDescription), for: id) }
    }

    /// Moves all sessions of Antigravity to the account of the last sign-in. A working session follows after its turn.
    private func switchSessions() async {
        let open = openSessions(.antigravity).filter { $0.status != "disconnected" || sessions[$0.id]?.lostSignIn == true }
        let busy = open.filter { ["working", "blocked", "connecting"].contains($0.status) || sending.contains($0.id) }
        reconnectsWhenIdle.formUnion(busy.map(\.id))
        await reconnect(open.map(\.id).filter { !reconnectsWhenIdle.contains($0) })
    }

    func reconnectOnceIdle(_ id: String) {
        guard reconnectsWhenIdle.contains(id), isIdle(id) else { return }
        Task {
            if reconnectsWhenIdle.contains(id), isIdle(id) { await reconnect(id) }
        }
    }

    private func isIdle(_ id: String) -> Bool {
        guard let status = state.session(id)?.status else { return false }
        return ["idle", "done"].contains(status) && !sending.contains(id) && !transitioning.contains(id)
    }
}

// MARK: Sign-In, Sign-Out, and Restart

extension SessionEngine {
    private static let signInTimeout: Duration = .seconds(600)

    func perform(_ action: AccountAction, on provider: Provider) async throws -> AccountOverview {
        guard let service = accountService(provider) else { throw AgentError.unsupported("Sign-in") }
        var page: URL?
        switch action {
        case .signIn, .signOut, .restart: try requireRunning(provider)
        case .check, .cancel: break
        }
        switch action {
        case .check: await refreshAccount(provider, starting: true)
        case .signIn(let method): page = try await signIn(provider, method: method, using: service)
        case .cancel:
            guard record(provider).activity == .signingIn else { break }
            let task = record(provider).task
            change(provider) {
                $0.activity = nil
                $0.task = nil
            }
            invalidate(provider)
            task?.cancel()
            // A canceled switch can leave the agent signed out.
            await task?.value
            await refreshAccount(provider)
        case .signOut:
            guard record(provider).activity == nil else { throw RuntimeError("Sign-in in progress") }
            try await service.signOut()
            invalidate(provider)
            await refreshAccount(provider)
        case .restart: try restart(provider, using: service)
        }
        var overview = accountOverview(watching: [])
        overview.page = page
        return overview
    }

    /// Discards the reports of checks that started earlier.
    private func invalidate(_ provider: Provider) {
        change(provider) {
            $0.epoch = UUID()
            $0.refresh = nil
        }
    }

    /// Returns the page to open once the agent waits for the browser; nil when the agent opened it, or when the sign-in
    /// ended before.
    private func signIn(_ provider: Provider, method: String, using service: any AccountService) async throws -> URL? {
        guard record(provider).activity == nil else { throw RuntimeError("Sign-in in progress") }
        let replacing = if case .signedIn = record(provider).state.report { true } else { false }
        let (pages, opened) = AsyncStream<URL?>.makeStream()
        begin(.signingIn, provider) {
            defer { opened.finish() }
            try await withDeadline(Self.signInTimeout, "Sign-in timed out") {
                try await service.signIn(method: method, replacing: replacing) { opened.yield($0) }
            }
        } completed: { engine in
            engine.change(provider) { $0.state.signIn() }
            // A running Antigravity process keeps the previous account.
            if provider == .antigravity { await engine.switchSessions() }
        }
        let epoch = record(provider).epoch
        for await page in pages { return record(provider).epoch == epoch ? page : nil }
        return nil
    }

    private func restart(_ provider: Provider, using service: any AccountService) throws {
        guard record(provider).activity == nil else { throw RuntimeError("Restart in progress") }
        let connected = openSessions(provider).filter { $0.status != "disconnected" }.map(\.id)
        begin(.restarting, provider) {
            try await service.restart()
        } completed: { engine in
            engine.change(provider) { $0.state.restart() }
            await engine.reconnect(connected)
        }
    }

    /// The activity shows until the sessions are ready for a message.
    private func begin(_ activity: AgentAccount.Activity, _ provider: Provider,
                       _ work: @escaping @Sendable () async throws -> Void,
                       completed: @escaping @Sendable (isolated SessionEngine) async -> Void) {
        invalidate(provider)
        let epoch = record(provider).epoch
        change(provider) {
            $0.activity = activity
            $0.problem = nil
        }
        let task = Task {
            var problem: String?
            do {
                try await work()
                guard record(provider).epoch == epoch else { return }
                await completed(self)
                if record(provider).epoch == epoch, let service = accountService(provider) {
                    await readAccount(provider, from: service, starting: false)
                }
            } catch { problem = error.localizedDescription }
            guard record(provider).epoch == epoch else { return }
            change(provider) {
                $0.activity = nil
                $0.task = nil
                $0.problem = problem
                if problem == nil { $0.completed += 1 }
            }
        }
        change(provider) { $0.task = task }
    }

    /// Ends sign-ins in progress: the Codex daemon outlives the service and would keep waiting for the browser.
    func endAccountTasks() async {
        let tasks = accounts.values.compactMap(\.task)
        guard !tasks.isEmpty else { return }
        tasks.forEach { $0.cancel() }
        await wait(atMost: .seconds(3)) { for task in tasks { await task.value } }
    }
}
