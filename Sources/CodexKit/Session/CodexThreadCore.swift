import AgentKit
import Foundation
import HerdrKit
import Synchronization

/// Live state of one Codex thread, which this client owns and resumes on each connection.
///
/// Contract:
/// - Attaches on each connection: resumes the thread with `excludeTurns` (a thread this client just started is
///   subscribed already, `started`), reads settings, models, and rate limits, and pages history newest first. After
///   `retryLimit` failed attempts the conversation stream finishes with the reason.
/// - Status shows from the `thread/resume` result (settings, directory, name) and the token usage the daemon sends
///   after it, before the model catalog and rate limits arrive.
/// - A thread without rollout yet (before its first prompt) shows as an empty, complete conversation, with status
///   from `thread/read` (model, effort, directory, read again after each setting the app changes, since no
///   notification reaches an unsubscribed client), and is resumed again with backoff.
/// - Live notifications apply while history loads; items keep their ids across pages and reconnects.
/// - A prompt waits for the attach to subscribe the connection (at most `subscribeWait`; not while the thread is
///   unrecorded): the daemon sends the items of a turn to subscribed clients only, so a prompt sent right
///   after a launch would start a turn the chat never shows.
/// - `thread/reverted` attaches again: the daemon reloads a reverted thread, which ends the subscription.
/// - A disconnect withdraws pending requests; the next connection attaches again from scratch.
/// - Failures reach the chat as notices with stable ids (`problem:attach`, `problem:history`, `problem:models`,
///   `problem:limits`, `problem:status`, `decode:<method>`) carrying the reason; attach, history pages and the catalog
///   retry with backoff until the client stops, and the notice leaves on success. A refused `account/rateLimits/read`
///   (an account without rate limits) is no problem and is not retried. Reads beside them (subagent threads, activity
///   lookups, background shells, subagent history pages) retry with backoff up to `retryLimit` attempts, logging each
///   failure.
/// - Every server request of the thread reaches `requests()`; one the app cannot render offers only Deny.
/// - The thread asks the user when the auto-review of an approval times out: Codex rejects the action and lets the
///   agent retry it, so the running turn gets the user as reviewer (`turn/settings/update`) until one approval of the
///   turn is answered, then auto-review again, unless the thread settings name another reviewer by then. Reviews of
///   subagent threads keep the reviewer. The change applies from the next
///   step of the turn, so a retry in a step that began before it is auto-reviewed once more.
/// - `/approve` (`offerDenials`) asks which action auto-review denied may be retried once
///   (`AutoReviewDenials`, the denials received since the thread was opened, without subagent threads); the answer goes
///   out as `thread/approveGuardianDeniedAction`, which starts no turn and leaves the retry to auto-review.
/// - `SessionStatus.phase` follows `ThreadActivity` over the notifications of the thread and of every other thread
///   (subagent threads), looking up the parents of unknown threads and the status of a found descendant with
///   `thread/read`; nil before the first attach and after a
///   disconnect, until the next attach. An activity notification that does not decode logs, and for this thread shows
///   `decode:<method>`.
/// - Prompts (`send`, skills, `/plan <prompt>`) start a turn while idle. During a turn, explicit delivery
///   steers or queues regardless of subagent activity. Without a delivery preference, prompts steer only
///   during a subagent wait. Queued prompts wait in the server queue of the
///   thread (`thread/queue/add`, `clientUserMessageId` = `PromptSubmission.clientID`), which the daemon drains after
///   the turn, one turn per entry, each starting with a `userMessage` whose `clientId` is that id. The conversation
///   lists the queue (`.queuedPrompts`, from `thread/queue/list` after each attach and each `thread/queue/changed`).
///   The daemon drains nothing after an interrupted turn, so `interrupt` starts the queue (`thread/queue/start`) once
///   the turn ended, as an interrupt does in Claude Code; an entry added while the turn ended is started the same way.
///   `discardQueuedPrompts` deletes every listed entry.
/// - `sendNow` (Claude Code `chat:sendNow`): each entry of the server queue, read afresh and oldest first, leaves the
///   queue (`thread/queue/delete`) and goes out with its input and client id, then the prompt; each through `turn/steer`
///   into the running turn, else `turn/start`, which a turn started a moment earlier joins (Q12). An entry the daemon
///   started before its delete (`deleted` false) is skipped.
/// - Async questions (`AsyncQuestions`) reach `requests()` beside server requests, derived from the conversation after
///   each change, so a chat opened later still shows them; they outlive the turn. An answer goes out as the reply
///   envelope through `turn/steer` while a turn runs, else `turn/start`; Dismiss (`.deny`) hides the questions in this
///   app only, as Codex has nothing to decline: the core starts with `dismissedQuestions` hidden and reports each
///   dismissal to `dismissed`, so the owner keeps it beyond the core.
/// - Background shells (`BackgroundTerminals`): after the last history page of each attach, the core reads
///   `thread/backgroundTerminals/list`, so a shell started before the attach shows and a process the daemon lost shows
///   as stopped. A listed shell whose command item history omits shows in its turn, found in the rollout of the thread
///   (`RolloutCallOrigins`). `stopBackgroundShell` terminates the process of the shell (a process already gone reads
///   the list again instead); `stopBackgroundShells` closes every process of the thread
///   (`thread/backgroundTerminals/clean`, the TUI `/stop`).
/// - Subagents (multi-agent v2, Q12): the conversation lists them (`CodexSubagents`), with the nickname and role of
///   each subagent thread from one `thread/read` (asked for again on the next change once its retries fail), and
///   running while `ThreadActivity` finds its thread working. Each subagent thread started in this thread keeps its own
///   `ThreadConversation` from the notifications the daemon sends this connection for it, from the start on, so a
///   running turn shows although `thread/turns/list` returns its items only once the turn ends. `subagentSnapshot`
///   also loads the history of the subagent thread, again after each of its turns and after a reconnect; a failed page shows `problem:history` in the subagent conversation and is retried with backoff,
///   `retryLimit` attempts in all, after which the notice stays. `interruptSubagent` interrupts the running turn of the
///   subagent thread (`turn/interrupt`; v2 subagents take no direct input, so the chat sends them no messages). The
///   card of a subagent shows the closing message of the latest ended turn of its thread as its report: from the
///   notifications of the thread at each turn end, from its loaded history, and once per attach from its newest turn.
/// - Stops when the last reference goes away.
package final class CodexThreadCore: Sendable {
    /// One subagent thread started in this thread.
    private struct Child {
        var conversation: ThreadConversation
        /// Context size after the latest request of the subagent (`thread/tokenUsage/updated`).
        var contextTokens: Int?
        /// A snapshot asked for the history; it reloads after each turn and reconnect.
        var historyRequested = false
        var history: Task<Void, Never>?

        var progress: SubagentProgress {
            let tools = conversation.items.compactMap(\.tool)
            return SubagentProgress(
                toolCount: tools.count, lastTool: tools.last.map(SubagentProgress.Tool.init), contextTokens: contextTokens
            )
        }
    }

    private struct State {
        // The turn/start response can precede turn/started. Only use the response until the next turn event.
        var turnRevision = 0
        var activityRevision = 0
        var startingTurnID: String?
        var conversation: ThreadConversation
        var started: WireResumeResult?
        var settings: WireThreadSettings?
        var updatingFastMode = false
        var settingsRevision = 0
        /// `settings` come from `thread/read` while the thread cannot be resumed; no notification reports changes then.
        var settingsSeeded = false
        /// Rollout file of the thread (`thread/resume`); turns of background shells that history omits come from it.
        var rolloutPath: String?
        var models: [WireModel]?
        var status = SessionStatus()
        var contextModel: String?
        var usageRevision = 0
        var windowRevision = 0
        var statusKnown = false
        var pending: [PendingRequest] = []
        /// Running turn whose approvals go to the user after an auto-review timed out.
        var userReviewedTurn: String?
        var denials = AutoReviewDenials()
        var activity: ThreadActivity
        /// Async questions still open, from the conversation (`AsyncQuestions.pending`).
        var asyncRequests: [AgentRequest] = []
        /// Async question ids answered or dismissed in this app; left out of `asyncRequests` before the reply arrives.
        var settledQuestions: Set<String> = []
        var pump: Task<Void, Never>?
        var attach: Task<Void, Never>?
        /// Loads models and rate limits until both arrive; runs beside the history.
        var catalog: Task<Void, Never>?
        /// The connection has not subscribed to the thread yet (`thread/resume`) and an attach may still subscribe it;
        /// a prompt sent now would start a turn whose items never reach this connection.
        var subscribing = true
        /// Subagent threads by thread id.
        var children: [String: Child] = [:]
        /// Subagent threads whose nickname and role were asked for (`thread/read`).
        var infoRequested: Set<String> = []
        /// Server queue of the thread (`thread/queue/list`), oldest first.
        var queue: [QueuedPrompt] = []
        /// Queue reads started and applied; a read applies only when no later read applied before it.
        var queueReadsStarted = 0
        var queueReadApplied = 0
    }

    package let threadID: String
    let sessionID: AgentSessionID
    private let client: CodexClient
    private let workspaceRoots: [String]
    private let retryDelay: Duration
    private let now: @Sendable () -> Date
    /// Receives the ids of async questions dismissed in the app, to keep beyond the core.
    private let dismissed: @Sendable (Set<String>) -> Void
    /// Called when the daemon read the configuration files for this thread: it started or loaded the thread. A
    /// thread that stays loaded keeps the values of its last load.
    private let configured: @Sendable () -> Void
    private let state: Mutex<State>
    private let conversationSubscribers = Subscribers<ConversationUpdate>()
    private let statusSubscribers = Subscribers<SessionStatus>()
    private let requestSubscribers = Subscribers<[AgentRequest]>()
    /// Skills of the latest `skills/list`, for routing `/<skill>` (`CodexThreadCore+Commands`).
    let skillCache = Mutex<[CodexSkill]?>(nil)

    static let historyPageSize = 20
    /// Attempts of a bounded retry (`withRetries`, subagent history) before it gives up.
    static let retryLimit = 5
    /// A prompt can outlast this wait only when no additional folders need confirmation.
    static let subscribeWait: Duration = .seconds(5)

    init(
        threadID: String, client: CodexClient, started: WireResumeResult? = nil, workspaceRoots: [String] = [],
        retryDelay: Duration = .seconds(2),
        now: @escaping @Sendable () -> Date = Date.init,
        dismissedQuestions: Set<String> = [], dismissed: @escaping @Sendable (Set<String>) -> Void = { _ in },
        configured: @escaping @Sendable () -> Void = {}
    ) {
        self.threadID = threadID
        sessionID = AgentSessionID(kind: .codex, value: threadID)
        self.client = client
        self.workspaceRoots = workspaceRoots
        self.retryDelay = retryDelay
        self.now = now
        self.dismissed = dismissed
        self.configured = configured
        var state = State(conversation: ThreadConversation(now: now), activity: ThreadActivity(rootThreadID: threadID))
        state.started = started
        state.settledQuestions = dismissedQuestions
        self.state = Mutex(state)
    }

    deinit {
        let tasks = state.withLock { [$0.pump, $0.attach, $0.catalog] + $0.children.values.map(\.history) }
        for task in tasks { task?.cancel() }
        conversationSubscribers.finish()
        statusSubscribers.finish()
        requestSubscribers.finish()
    }

    // MARK: Streams

    package func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        // Subscribes first: a connection that fails at once ends only the streams that exist.
        defer { start() }
        return state.withLock { state in
            let conversation = state.conversation.conversation
            var initial: [ConversationUpdate] = [.reset(conversation.items, isComplete: conversation.isComplete)]
            if conversation.title != nil { initial.append(.title(conversation.title)) }
            if conversation.compacting != nil { initial.append(.compacting(conversation.compacting)) }
            if !conversation.backgroundShells.isEmpty { initial.append(.backgroundShells(conversation.backgroundShells)) }
            if !conversation.subagents.isEmpty { initial.append(.subagents(conversation.subagents)) }
            // Also when empty: a reader that followed another backend of the thread may hold an older queue.
            initial.append(.queuedPrompts(state.queue))
            return conversationSubscribers.stream(initial: initial)
        }
    }

    // MARK: Subagents

    package func subagentSnapshot(_ subagent: Subagent) async -> ([ConversationItem], SubagentProgress) {
        guard let thread = subagent.agentID else { return ([], SubagentProgress()) }
        if state.withLock({ requestHistory(of: thread, &$0) }) { loadChildHistory(thread) }
        let history = state.withLock { $0.children[thread]?.history }
        await history?.value
        return state.withLock { state in
            guard let child = state.children[thread] else { return ([], SubagentProgress()) }
            return (child.conversation.items, child.progress)
        }
    }

    /// Stops the running turn of the subagent thread; the turn from its notifications, else from its newest turn.
    /// Returns the commands of the thread, which `turn/interrupt` leaves running. Without a running turn, the subagent
    /// takes the end of its newest turn; throws when it still shows running.
    package func interrupt(subagent: Subagent) async throws -> [BackgroundShell] {
        guard let thread = subagent.agentID else { throw AgentError.unavailable("Codex has not reported the subagent thread yet") }
        var turnID = state.withLock { $0.children[thread]?.conversation.activeTurnID }
        if turnID == nil {
            let page = try await call(
                "thread/turns/list", ["threadId": .string(thread), "sortDirection": "desc", "itemsView": "summary", "limit": 1]
            ).decode(WirePage<WireTurn>.self)
            turnID = page.data.first { $0.status == "inProgress" }?.id
            if turnID == nil {
                let isFinished = state.withLock { state in
                    if let newest = page.data.first { publishTurn(newest.status, of: thread, &state) }
                    return state.conversation.conversation.subagents.first { $0.id == subagent.id }?.isFinished ?? true
                }
                guard isFinished else { throw AgentError.rejected("Codex reports no running turn for this subagent.") }
            }
        }
        guard let turnID else { return [] }
        _ = try await call("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turnID)])
        do {
            return try await listTerminals(of: thread).map { terminal in
                BackgroundShell(
                    id: terminal.itemId, entryID: terminal.itemId, taskID: terminal.processId,
                    title: BackgroundShell.title(nil, command: terminal.command), command: terminal.command
                )
            }
        } catch {
            throw AgentError.deliveredWithProblem(
                "Stopped the subagent, but couldn't check for running commands: \(CodexClient.reason(error))"
            )
        }
    }

    package func stopShells(_ shells: [BackgroundShell], of subagent: Subagent) async throws {
        guard let thread = subagent.agentID else { throw AgentError.unavailable("Codex has not reported the subagent thread yet") }
        // One failure must not keep the other commands running.
        var failure: Error?
        for process in shells.compactMap(\.taskID) {
            do { _ = try await terminate(process, of: thread) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// Creates the child of `thread` when missing and marks its history requested; true when no load ran before.
    private func requestHistory(of thread: String, _ state: inout State) -> Bool {
        var child = state.children[thread] ?? newChild()
        let load = !child.historyRequested
        child.historyRequested = true
        state.children[thread] = child
        return load
    }

    private func newChild() -> Child { Child(conversation: ThreadConversation(now: now)) }

    /// Applies a notification of a subagent thread of this thread; false for any other thread.
    private func handleChild(_ thread: String, _ method: String, _ params: JSONValue) -> Bool {
        let reload = state.withLock { state -> Bool? in
            guard state.children[thread] != nil || state.conversation.subagents.threadIDs.contains(thread) else { return nil }
            if state.children[thread] == nil { state.children[thread] = newChild() }
            // Mutated in place: a copy of the child would copy its item array on every delta.
            _ = state.children[thread]!.conversation.handle(method: method, params: params)
            if method == "thread/tokenUsage/updated" {
                do {
                    let usage = try params.decode(WireTokenUsageEvent.self)
                    state.children[thread]!.conversation.recordUsage(usage)
                    state.children[thread]!.contextTokens = usage.tokenUsage.last.totalTokens
                } catch {
                    client.log("codex: cannot read \(method) of subagent thread \(thread): \(error)")
                }
            }
            if method == "turn/started" || method == "turn/completed" {
                // `turn/interrupt` on the child ends its turn without a root `subAgentActivity` item.
                publishTurn(params["turn"]?["status"]?.stringValue ?? "", of: thread, &state)
            }
            if method == "turn/completed" { publishReport(thread, &state) }
            return method == "turn/completed" && state.children[thread]!.historyRequested
        }
        guard let reload else { return false }
        if reload { loadChildHistory(thread) }
        return true
    }

    /// Loads every history page of a subagent thread, replacing a load in progress.
    private func loadChildHistory(_ thread: String) {
        let task = Task { [weak self] in
            guard let self else { return }
            var cursor: String?
            var attempt = 0
            while !Task.isCancelled {
                var params: [String: JSONValue] = [
                    "threadId": .string(thread), "sortDirection": "desc", "itemsView": "full", "limit": .int(Self.historyPageSize),
                ]
                if let cursor { params["cursor"] = .string(cursor) }
                do {
                    let page = try await client.request("thread/turns/list", .object(params)).decode(WirePage<WireTurn>.self)
                    guard !Task.isCancelled else { return }
                    cursor = page.nextCursor
                    attempt = 0
                    updateChild(thread) { child in
                        _ = child.conversation.loadHistory(page.data, isComplete: page.nextCursor == nil)
                        _ = child.conversation.problem("history", nil)
                    }
                    if cursor == nil { return }
                } catch {
                    let reason = CodexClient.reason(error)
                    client.log("codex: loading history of subagent thread \(thread) failed: \(reason)")
                    guard !client.isStopped else { return }
                    attempt += 1
                    let final = attempt >= Self.retryLimit
                    let text = "Flock could not load the history of this subagent: \(reason)." + (final ? "" : " Retrying.")
                    updateChild(thread) { child in _ = child.conversation.problem("history", text) }
                    guard !final, (try? await Task.sleep(for: backoff(attempt - 1))) != nil else { return }
                }
            }
        }
        state.withLock { state in
            state.children[thread]?.history?.cancel()
            state.children[thread]?.history = task
        }
    }

    /// Applies `change` to the child of `thread` and publishes its report.
    private func updateChild(_ thread: String, _ change: (inout Child) -> Void) {
        state.withLock { state in
            guard state.children[thread] != nil else { return }
            // Mutated in place: a copy of the child would copy its item array on every page.
            change(&state.children[thread]!)
            publishReport(thread, &state)
        }
    }

    /// Gives the subagent of `thread` the status of its latest turn.
    private func publishTurn(_ status: String, of thread: String, _ state: inout State) {
        for update in state.conversation.subagentTurn(thread, status: status) { conversationSubscribers.yield(update) }
    }

    /// Gives the subagent card of `thread` the closing message of the latest ended turn of its child conversation.
    private func publishReport(_ thread: String, _ state: inout State) {
        guard let report = state.children[thread]?.conversation.report else { return }
        for update in state.conversation.subagentReport(thread, report) { conversationSubscribers.yield(update) }
    }

    /// Report and end of a subagent thread no notification of this connection covered: from its newest turn.
    private func loadReport(of thread: String) async {
        do {
            let page = try await client.request(
                "thread/turns/list", ["threadId": .string(thread), "sortDirection": "desc", "itemsView": "full", "limit": 1]
            ).decode(WirePage<WireTurn>.self)
            var history = ThreadConversation(now: now)
            _ = history.loadHistory(page.data, isComplete: false)
            state.withLock { state in
                for update in state.conversation.subagentReport(thread, history.report) { conversationSubscribers.yield(update) }
                if let newest = page.data.first { publishTurn(newest.status, of: thread, &state) }
            }
        } catch {
            client.log("codex: loading the report of subagent thread \(thread) failed: \(CodexClient.reason(error))")
        }
    }

    /// Reads nickname and role of subagent threads not asked for yet.
    private func readSubagentThreads(_ state: inout State) {
        let threads = state.conversation.subagents.threadIDs.subtracting(state.infoRequested)
        guard !threads.isEmpty else { return }
        state.infoRequested.formUnion(threads)
        for thread in threads {
            Task { [weak self] in
                guard let self else { return }
                guard let read = await withRetries("reading subagent thread \(thread)", { try await self.readThread(thread) }) else {
                    // Asked for again on the next change of the conversation.
                    self.state.withLock { _ = $0.infoRequested.remove(thread) }
                    return
                }
                let info = CodexSubagents.ThreadInfo(nickname: read.agentNickname, role: read.agentRole)
                self.state.withLock { state in
                    for update in state.conversation.subagentThread(thread, info) { conversationSubscribers.yield(update) }
                }
                await loadReport(of: thread)
            }
        }
    }

    package func status() -> AsyncStream<SessionStatus> {
        start()
        return state.withLock { state in
            statusSubscribers.stream(initial: state.statusKnown ? [state.status] : [])
        }.nonThrowing()
    }

    package func requests() -> AsyncStream<[AgentRequest]> {
        start()
        return state.withLock { state in
            requestSubscribers.stream(initial: [Self.requests(state)])
        }.nonThrowing()
    }

    // MARK: Controls

    package var nativeActivity: SessionActivity? {
        state.withLock { state in
            state.activity.phase.map { SessionActivity(phase: $0, awaitsUser: state.activity.awaitsUser) }
        }
    }

    package var activeTurnID: String? { state.withLock { $0.conversation.activeTurnID } }

    package func send(_ prompt: PromptSubmission) async throws {
        start()
        try await deliver(input: input(prompt), submission: prompt)
    }

    private func input(_ prompt: PromptSubmission) async throws -> [JSONValue] {
        guard prompt.files.allSatisfy(\.isFileURL) else { throw AgentError.invalidResponse("Choose a local file.") }
        if prompt.files.contains(where: { Self.mediaExtensions.contains($0.pathExtension.lowercased()) }) {
            // The composer can submit the first prompt before the background model list arrives.
            let deadline = ContinuousClock.now + Self.subscribeWait
            while state.withLock({ $0.subscribing || $0.models == nil }) {
                guard ContinuousClock.now < deadline else {
                    throw AgentError.unavailable("Couldn't send attachments: Codex is still loading model capabilities.")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let modalities: [String]? = state.withLock { state in
            let model = state.status.setting(.model)?.current
            return state.models?.first { $0.model == model }?.inputModalities
        }
        let resolved = try await resolveSkills(in: prompt.text)
        var input = resolved.items
        var lines = [resolved.text]
        for file in prompt.files {
            let ext = file.pathExtension.lowercased()
            // Older servers omit modalities but already accept local images.
            if Self.imageExtensions.contains(ext), modalities?.contains("image") != false {
                input.append(["type": "localImage", "path": .string(file.path)])
            } else if Self.audioExtensions.contains(ext), modalities?.contains("audio") == true {
                input.append(["type": "localAudio", "path": .string(file.path)])
            } else {
                lines.append(file.path)
            }
        }
        let text = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        if !text.isEmpty { input.insert(["type": "text", "text": .string(text), "text_elements": []], at: 0) }
        return input
    }

    /// Sends the server queue, then `prompt`, right away (see the type contract).
    package func sendNow(_ prompt: PromptSubmission?) async throws {
        start()
        let prepared: [JSONValue]?
        if let prompt { prepared = try await input(prompt) } else { prepared = nil }
        try await awaitSubscription()
        for entry in try await listQueue() {
            let deleted = try await call(
                "thread/queue/delete", ["threadId": .string(threadID), "queuedSubmissionId": .string(entry.id)]
            )
            guard deleted["deleted"]?.boolValue != false else { continue }
            try await startOrSteer(input: entry.rawInput, clientID: entry.clientUserMessageId ?? UUID().uuidString)
        }
        if let prompt, let prepared { try await startOrSteer(input: prepared, clientID: prompt.clientID) }
    }

    private var runningOrStartingTurnID: String? {
        state.withLock { $0.conversation.activeTurnID ?? $0.startingTurnID }
    }

    func deliver(input: [JSONValue], submission: PromptSubmission) async throws {
        let clientID = submission.clientID
        if submission.delivery == .steer {
            return try await startOrSteer(input: input, clientID: clientID)
        }
        try await awaitSubscription()
        let (turnID, path) = state.withLock { ($0.conversation.activeTurnID, $0.rolloutPath) }
        if submission.delivery == nil, let turnID, let path,
           let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
           RolloutTail.waitingForSubagents(in: data, turnID: turnID), activeTurnID == turnID {
            return try await steer(input: input, clientID: clientID, turnID: turnID)
        }
        guard runningOrStartingTurnID != nil else {
            return try await startTurn(input: input, clientID: clientID)
        }
        let added = try await call("thread/queue/add", [
            "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
        ])
        // The turn ended meanwhile: the daemon starts the entry unless that turn was interrupted.
        if runningOrStartingTurnID == nil, let entry = added["queuedSubmission"]?["id"]?.stringValue {
            await startQueue(entry)
        }
    }

    /// Starts the queued entry `entry`, else the first one, while the thread is idle; a refusal (a turn runs, the queue
    /// is empty) only logs, since the daemon then drains the queue itself or has nothing to start.
    private func startQueue(_ entry: String? = nil) async {
        var params: [String: JSONValue] = ["threadId": .string(threadID)]
        if let entry { params["queuedSubmissionId"] = .string(entry) }
        do {
            _ = try await call("thread/queue/start", .object(params))
        } catch {
            client.log("codex: starting the queue of \(threadID) failed: \(CodexClient.reason(error))")
        }
    }

    /// Waits up to `subscribeWait` for the attach to subscribe the connection, since a turn started earlier sends its
    /// items to subscribed clients only (Q12).
    private func awaitSubscription() async throws {
        let deadline = ContinuousClock.now + Self.subscribeWait
        while state.withLock({ $0.subscribing }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        if !workspaceRoots.isEmpty, state.withLock({ $0.subscribing }) {
            throw AgentError.rejected("Couldn't send prompt: Codex hasn't confirmed the selected folders.")
        }
    }

    /// Starts a turn with `input`, or steers the running one (send now, and answers to async questions, which belong to
    /// the running turn); first waits for the subscription like `deliver`.
    func startOrSteer(input: [JSONValue], clientID: String) async throws {
        try await awaitSubscription()
        if let turnID = runningOrStartingTurnID {
            try await steer(input: input, clientID: clientID, turnID: turnID)
        } else {
            try await startTurn(input: input, clientID: clientID)
        }
    }

    private func startTurn(input: [JSONValue], clientID: String) async throws {
        let revision = state.withLock { state in
            state.activityRevision += 1
            return state.turnRevision
        }
        let response = try await call("turn/start", [
            "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
        ])
        if let turn = response["turn"], turn["status"] == "inProgress" {
            state.withLock { state in
                if state.turnRevision == revision { state.startingTurnID = turn["id"]?.stringValue }
            }
        }
    }

    private func steer(input: [JSONValue], clientID: String, turnID: String) async throws {
        _ = try await call("turn/steer", [
            "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
            "expectedTurnId": .string(turnID),
        ])
    }

    package func interrupt() async throws {
        guard let turnID = runningOrStartingTurnID else { return }
        _ = try await call("turn/interrupt", ["threadId": .string(threadID), "turnId": .string(turnID)])
        guard !state.withLock({ $0.queue.isEmpty }) else { return }
        Task { [weak self] in
            let deadline = ContinuousClock.now + Self.subscribeWait
            while let self, self.activeTurnID == turnID, ContinuousClock.now < deadline {
                guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
            }
            guard let self, self.activeTurnID == nil else { return }
            await self.startQueue()
        }
    }

    /// Requests the end of the running turn and of the turns of its subagents. Returns once the requests are written,
    /// also while the daemon is suspended; the result waits for the replies and throws the first failure of a turn that
    /// still runs. Queued messages stay queued.
    package func postInterrupt() async throws -> @Sendable () async throws -> Void {
        let turns = state.withLock { state in
            // The main agent first: it would react to the end of a subagent.
            [(threadID, state.conversation.activeTurnID ?? state.startingTurnID)]
                + state.children.map { ($0.key, $0.value.conversation.activeTurnID) }
        }
        var posted: [(thread: String, turn: String, reply: @Sendable () async throws -> JSONValue)] = []
        for case let (thread, turn?) in turns {
            posted.append((thread, turn, try await client.post(
                "turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)], timeout: .seconds(10)
            )))
        }
        return { [self, posted] in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (thread, turn, reply) in posted {
                    group.addTask {
                        do { _ = try await reply() } catch let error as CodexServerError {
                            // The turn can end before the request arrives, and its end can follow the reply.
                            let deadline = ContinuousClock.now + .seconds(1)
                            while self.isRunning(turn, of: thread) {
                                guard ContinuousClock.now < deadline else { throw error }
                                try await Task.sleep(for: .milliseconds(25))
                            }
                        }
                    }
                }
                var failure: (any Error)?
                while let result = await group.nextResult() {
                    if case .failure(let error) = result { failure = failure ?? error }
                }
                if let failure { throw failure }
            }
        }
    }

    private func isRunning(_ turn: String, of thread: String) -> Bool {
        state.withLock { state in
            guard thread != threadID else { return (state.conversation.activeTurnID ?? state.startingTurnID) == turn }
            return state.children[thread]?.conversation.activeTurnID == turn
        }
    }

    // MARK: Queue

    package func recallQueued(clientID: String) async throws {
        let stale = AgentError.rejected("The Codex prompt is no longer queued.")
        guard let entry = try await listQueue().first(where: { $0.clientUserMessageId == clientID }) else { throw stale }
        // The daemon can start the prompt between listing and deleting.
        let result = try await call(
            "thread/queue/delete", ["threadId": .string(threadID), "queuedSubmissionId": .string(entry.id)]
        )
        guard result["deleted"]?.boolValue == true else { throw stale }
    }

    /// Deletes every entry of the server queue, read afresh.
    package func discardQueuedPrompts(matching prompts: [String]? = nil) async throws {
        let entries = try await listQueue()
        if let prompts {
            let queue = entries.map(ItemMapper.queuedPrompt)
            func lines(_ texts: [String]) -> [String] {
                // ItemMapper already restored explicit skills. Preserve literal dollar signs in the deletion check.
                texts.flatMap { $0.components(separatedBy: "\n") }.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            }
            guard queue.allSatisfy({ $0.fileCount == 0 }), lines(queue.map(\.text)) == lines(prompts) else {
                throw AgentError.rejected("The Codex prompt queue changed.")
            }
        }
        for entry in entries {
            _ = try await call("thread/queue/delete", ["threadId": .string(threadID), "queuedSubmissionId": .string(entry.id)])
        }
    }

    // A failed queue refresh leaves the previous snapshot visible. Confirm before unattended compaction.
    package func queueIsEmpty() async throws -> Bool {
        try await listQueue().isEmpty
    }

    /// Makes the daemon drop the thread and its subagents, so that the next `thread/resume` reads the configuration
    /// files; no other request unloads a thread on demand. The thread keeps its model, effort, permissions, and
    /// collaboration mode.
    package func unload() async throws {
        // A cancellation between the requests would leave the thread archived.
        try await Task { [client, threadID] in
            let params: JSONValue = ["threadId": .string(threadID)]
            do {
                _ = try await client.request("thread/archive", params)
            } catch let error as CodexServerError {
                // An earlier unload may have left the thread archived.
                guard (try? await client.request("thread/unarchive", params)) != nil else {
                    throw AgentError.rejected(error.message)
                }
                return
            }
            var attempt = 1
            while true {
                do {
                    _ = try await client.request("thread/unarchive", params)
                    return
                } catch {
                    guard attempt < Self.retryLimit else {
                        throw AgentError.rejected("Codex left the session archived: \(CodexClient.reason(error)). "
                            + "Run `codex unarchive \(threadID)`")
                    }
                    attempt += 1
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
        }.value
    }

    /// Every entry of the server queue, oldest first.
    private func listQueue() async throws -> [WireQueuedSubmission] {
        var entries: [WireQueuedSubmission] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = ["threadId": .string(threadID)]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await call("thread/queue/list", .object(params)).decode(WirePage<WireQueuedSubmission>.self)
            entries += page.data
            cursor = page.nextCursor
        } while cursor != nil
        return entries
    }

    /// Reads the server queue into the conversation; a read that finishes after a later one changes nothing.
    private func refreshQueue() async {
        let read = state.withLock { state in
            state.queueReadsStarted += 1
            return state.queueReadsStarted
        }
        let entries: [WireQueuedSubmission]
        do {
            entries = try await listQueue()
        } catch {
            client.log("codex: listing the queue of \(threadID) failed: \(CodexClient.reason(error))")
            return
        }
        let queue = entries.map(ItemMapper.queuedPrompt)
        state.withLock { state in
            guard read > state.queueReadApplied else { return }
            state.queueReadApplied = read
            guard queue != state.queue else { return }
            state.queue = queue
            conversationSubscribers.yield(.queuedPrompts(queue))
        }
    }

    func setFastMode(_ value: String?) async throws -> Bool {
        let (settings, models, revision) = try state.withLock { state in
            guard !state.updatingFastMode else { throw AgentError.unavailable("Fast Mode is already changing.") }
            guard let settings = state.settings else { throw AgentError.unavailable("Codex settings are still loading.") }
            state.updatingFastMode = true
            return (settings, state.models ?? [], state.settingsRevision)
        }
        defer { state.withLock { $0.updatingFastMode = false } }
        let next = value ?? (settings.serviceTier == "priority" ? "off" : "on")
        let params = try SettingsMapper.update(
            .fastMode, to: next, threadID: threadID, current: settings, models: models
        )
        _ = try await call("thread/settings/update", params)
        // A second toggle can arrive after the reply but before the settings notification.
        updateStatus { state in
            guard state.settingsRevision == revision else { return }
            state.settings?.serviceTier = params["serviceTier"]?.stringValue
        }
        return next == "on"
    }

    package func cycleCollaborationMode() async throws -> String {
        let current = state.withLock { $0.settings?.collaborationMode?.mode }
        let next = current == "plan" ? "default" : "plan"
        try await setSetting(SettingsMapper.collaboration, to: next)
        return next
    }

    package func setSetting(_ setting: AgentSettingID, to value: String) async throws {
        if setting == .fastMode {
            _ = try await setFastMode(value)
            return
        }
        let (settings, models) = state.withLock { ($0.settings, $0.models ?? []) }
        guard let settings else { throw AgentError.unavailable("the Codex thread has not reported its settings yet") }
        let params = try SettingsMapper.update(setting, to: value, threadID: threadID, current: settings, models: models)
        _ = try await call("thread/settings/update", params)
        if state.withLock({ $0.settingsSeeded }) { await seedStatusReportingFailure() }
    }

    package func respond(to requestID: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        if let request = state.withLock({ $0.asyncRequests.first { $0.id == requestID } }) {
            return try await answer(request, with: response)
        }
        if state.withLock({ $0.denials.request?.id == requestID }) {
            return try await answerDenials(requestID, with: response)
        }
        guard let pending = state.withLock({ $0.pending.first { $0.request.id == requestID } }) else {
            throw AgentError.requestGone(id: requestID)
        }
        let result = try RequestMapper.reply(to: pending, with: response)
        guard let connectionID = pending.connectionID else { throw AgentError.requestGone(id: requestID) }
        try await client.respond(to: pending.rpcID, result: result, on: connectionID)
        let answered = removeRequests { $0.connectionID == connectionID && $0.request.id == requestID }
        await restoreAutoReview(after: answered)
        return .accepted
    }

    /// Asks which recently denied action may be retried; false without denials.
    func offerDenials() -> Bool {
        state.withLock { state in
            guard state.denials.offer(session: sessionID, now: now()) else { return false }
            requestSubscribers.yield(Self.requests(state))
            return true
        }
    }

    private func answerDenials(_ requestID: String, with response: RequestResponse) async throws -> RequestOutcome {
        let review = try state.withLock { state -> ApprovalReview? in
            guard state.denials.request?.id == requestID else { throw AgentError.requestGone(id: requestID) }
            switch response {
            case .deny:
                state.denials.close()
                requestSubscribers.yield(Self.requests(state))
                return nil
            case let .answer(answers):
                guard let label = answers[AutoReviewDenials.questionID]?.first, let review = state.denials.take(label) else {
                    throw AgentError.invalidResponse("Choose a denied action.")
                }
                requestSubscribers.yield(Self.requests(state))
                return review
            case .choose, .release:
                throw AgentError.invalidResponse("questions take answers")
            }
        }
        guard let review else { return .accepted }
        do {
            _ = try await call("thread/approveGuardianDeniedAction", ["threadId": .string(threadID), "event": review.assessmentEvent])
        } catch {
            state.withLock { $0.denials.record(review) }
            throw error
        }
        // Codex starts no turn for the approval, so an idle agent does not retry by itself.
        let next = activeTurnID == nil ? "Ask Codex to retry it" : "Codex can retry it"
        let command = review.command
        let action = command == nil ? review.summary : "the command"
        let notice = Notice(kind: .info, text: "Approved one retry of \(action). \(next). Auto-review still checks the retry.", command: command)
        showLocal(.upsert([ConversationItem(id: "approved:\(review.reviewId)", timestamp: now(), content: .notice(notice))]))
        return .accepted
    }

    /// Sends the approvals of the running turn to the user after an auto-review timed out; see the type contract.
    private func askUser(after review: ApprovalReview) async {
        guard review.timedOut else { return }
        let changes = state.withLock { state in
            guard state.conversation.activeTurnID == review.turnId, state.userReviewedTurn == nil else { return false }
            state.userReviewedTurn = review.turnId
            return true
        }
        guard changes else { return }
        do {
            try await setReviewer("user", turnID: review.turnId)
        } catch {
            state.withLock { if $0.userReviewedTurn == review.turnId { $0.userReviewedTurn = nil } }
            problem("reviewer", "Couldn't switch approvals to you: \(CodexClient.reason(error))", kind: .warning)
        }
    }

    /// Gives the running turn auto-review back once one of its approvals was answered here or in another client.
    private func restoreAutoReview(after answered: [PendingRequest]) async {
        let turnID = state.withLock { state -> String? in
            guard let turnID = state.userReviewedTurn,
                  answered.contains(where: { $0.turnID == turnID && $0.isApproval }) else { return nil }
            state.userReviewedTurn = nil
            return state.settings.map(SettingsMapper.reviewer) == SettingsMapper.autoReview ? turnID : nil
        }
        guard let turnID else { return }
        do {
            try await setReviewer(SettingsMapper.autoReview, turnID: turnID)
        } catch {
            problem("reviewer", "Couldn't switch approvals back to auto-review: \(CodexClient.reason(error))", kind: .warning)
        }
    }

    /// Changes the reviewer of the turn only; a turn that ended meanwhile changes nothing.
    private func setReviewer(_ reviewer: String, turnID: String) async throws {
        _ = try await call("turn/settings/update", [
            "threadId": .string(threadID), "turnId": .string(turnID), "approvalsReviewer": .string(reviewer),
        ])
        problem("reviewer", nil)
    }

    /// Answers or dismisses async questions; see the type contract.
    private func answer(_ request: AgentRequest, with response: RequestResponse) async throws -> RequestOutcome {
        guard case let .questions(questions) = request.kind else { throw AgentError.requestGone(id: request.id) }
        switch response {
        case .deny:
            let ids = Set(questions.map(\.id))
            settle(ids)
            dismissed(ids)
            return .accepted
        case let .answer(answers):
            let replies = questions.compactMap { question -> QuestionReply? in
                guard let labels = answers[question.id], !labels.isEmpty else { return nil }
                return QuestionReply(questionID: question.id, question: question.question, answer: labels.joined(separator: ", "))
            }
            guard !replies.isEmpty else { throw AgentError.invalidResponse("no answer given") }
            let ids = Set(replies.map(\.questionID))
            settle(ids)
            do {
                let text: JSONValue = ["type": "text", "text": .string(AsyncQuestions.envelope(replies)), "text_elements": []]
                try await startOrSteer(input: [text], clientID: UUID().uuidString)
            } catch {
                settle(ids, false)
                throw error
            }
            return .accepted
        case .choose, .release:
            throw AgentError.invalidResponse("questions take answers")
        }
    }

    /// Adds `ids` to the settled questions, or removes them, and publishes the change.
    private func settle(_ ids: Set<String>, _ settled: Bool = true) {
        state.withLock { state in
            if settled { state.settledQuestions.formUnion(ids) } else { state.settledQuestions.subtract(ids) }
            refreshAsyncRequests(&state)
        }
    }

    /// Server requests, async questions and the question of `/approve`, oldest first.
    private static func requests(_ state: State) -> [AgentRequest] {
        let all = state.pending.map(\.request) + state.asyncRequests + [state.denials.request].compactMap(\.self)
        return all.enumerated().sorted { ($0.element.created, $0.offset) < ($1.element.created, $1.offset) }.map(\.element)
    }

    /// Derives the async questions from the conversation; yields the requests when they changed.
    private func refreshAsyncRequests(_ state: inout State) {
        var open = AsyncQuestions.pending(
            in: state.conversation.items, questions: state.conversation.asyncQuestions, excluded: state.settledQuestions,
            session: sessionID, now: now()
        )
        // A message without a timestamp is dated when first seen; the date stays across refreshes.
        let created = Dictionary(state.asyncRequests.map { ($0.id, $0.created) }, uniquingKeysWith: { first, _ in first })
        for index in open.indices { open[index].created = created[open[index].id] ?? open[index].created }
        guard open != state.asyncRequests else { return }
        state.asyncRequests = open
        requestSubscribers.yield(Self.requests(state))
    }

    package func rewind(beforePrompt promptID: String) async throws {
        guard let turnID = state.withLock({ $0.conversation.turn(of: promptID) }) else {
            throw AgentError.invalidResponse("no turn known for prompt \(promptID)")
        }
        _ = try await call("thread/revert", ["threadId": .string(threadID), "beforeTurnId": .string(turnID)])
    }

    package func rename(to name: String) async throws {
        _ = try await call("thread/name/set", ["threadId": .string(threadID), "name": .string(name)])
    }

    /// Only a confirmed idle root can invalidate local turn state. Live events win over a pending read.
    package func refreshStatus(timeout: Duration = .seconds(10)) async throws {
        let revision = state.withLock { $0.activityRevision }
        let thread = try await readThread(threadID, timeout: timeout)
        guard thread.status?.type == "idle" else {
            throw AgentError.rejected("Codex hasn’t reported this session as idle.")
        }
        try state.withLock { state in
            guard revision == state.activityRevision, !state.subscribing else {
                throw AgentError.rejected("Session activity changed. Try refreshing again.")
            }
            state.startingTurnID = nil
            state.activity.reconcileIdle()
            state.status.phase = state.activity.phase
            publishStatus(&state)
            conversationSubscribers.yield(state.conversation.reconcileIdle())
        }
    }

    package func runShellCommand(_ command: String, directory: String) async throws {
        guard activeTurnID == nil else { throw AgentError.rejected("Codex is busy.") }
        guard let cwd = settingsContext.directory, cwd == directory else {
            throw AgentError.rejected("The Codex working folder changed. Review the command again.")
        }
        _ = try await call("thread/shellCommand", ["threadId": .string(threadID), "command": .string(command)])
    }

    package func compact() async throws {
        _ = try await call("thread/compact/start", ["threadId": .string(threadID)])
    }

    package func stopBackgroundShell(_ id: BackgroundShell.ID) async throws {
        guard let process = state.withLock({ $0.conversation.processID(ofShell: id) }) else {
            throw AgentError.invalidResponse("no process known for shell \(id)")
        }
        if try await terminate(process, of: threadID) {
            state.withLock { state in
                if let update = state.conversation.terminating([id]) { conversationSubscribers.yield(update) }
            }
        } else {
            try await refreshTerminals()
        }
    }

    package func stopBackgroundShells() async throws {
        // Read before the call: the failed completions may arrive before its reply.
        let running = state.withLock { $0.conversation.conversation.backgroundShells.filter(\.isRunning).map(\.id) }
        _ = try await call("thread/backgroundTerminals/clean", ["threadId": .string(threadID)])
        state.withLock { state in
            if let update = state.conversation.terminating(running) { conversationSubscribers.yield(update) }
        }
        try await refreshTerminals()
    }

    /// `thread/backgroundTerminals/terminate`; false when the process was already gone.
    private func terminate(_ process: String, of thread: String) async throws -> Bool {
        let reply = try await call(
            "thread/backgroundTerminals/terminate", ["threadId": .string(thread), "processId": .string(process)]
        )
        return reply["terminated"]?.boolValue ?? false
    }

    /// Every running unified-exec process of `thread`.
    private func listTerminals(of thread: String) async throws -> [WireBackgroundTerminal] {
        var terminals: [WireBackgroundTerminal] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = ["threadId": .string(thread)]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await call("thread/backgroundTerminals/list", .object(params)).decode(WirePage<WireBackgroundTerminal>.self)
            terminals += page.data
            cursor = page.nextCursor
        } while cursor != nil
        return terminals
    }

    /// Reads the running unified-exec processes of the thread into the shell list.
    private func refreshTerminals() async throws {
        let terminals = try await listTerminals(of: threadID)
        let missing = state.withLock { $0.conversation.unplacedShells(terminals) }
        let origins = missing.isEmpty ? [:] : await shellOrigins(missing)
        state.withLock { state in
            for update in state.conversation.listed(terminals, origins: origins) { conversationSubscribers.yield(update) }
            updateDirectoryActivity(&state, older: true)
        }
    }

    /// Turns of the command items `ids` from the rollout of the thread; empty when the rollout is unreadable.
    private func shellOrigins(_ ids: Set<String>) async -> [String: RolloutCallOrigins.Origin] {
        guard let path = state.withLock({ $0.rolloutPath }) else { return [:] }
        let task = Task.detached(priority: .utility) { () -> [String: RolloutCallOrigins.Origin] in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return [:] }
            return RolloutCallOrigins.origins(of: ids, in: data)
        }
        return await task.value
    }

    private static let mediaExtensions = imageExtensions.union(audioExtensions)
    private static let audioExtensions: Set<String> = ["wav", "mp3", "m4a", "webm", "ogg"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tif", "tiff"]

    func log(_ line: String) { client.log(line) }

    /// A client request; error replies become `AgentError.rejected` with the server message.
    func call(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        do {
            return try await client.request(method, params)
        } catch let error as CodexServerError {
            throw AgentError.rejected(error.message)
        }
    }

    // MARK: Event Pump

    private func start() {
        client.start()
        state.withLock { state in
            guard state.pump == nil else { return }
            let events = client.events()
            state.pump = Task.detached { [weak self] in
                for await event in events {
                    guard let self else { return }
                    self.handle(event)
                }
            }
        }
    }

    private func handle(_ event: CodexClient.Event) {
        switch event {
        case .connected:
            startAttach()
            let reloads = state.withLock { state in
                state.children.filter(\.value.historyRequested).map(\.key)
            }
            for thread in reloads { loadChildHistory(thread) }
        case .disconnected:
            state.withLock { state in
                state.attach?.cancel()
                state.catalog?.cancel()
                state.models = nil
                for thread in state.children.keys { state.children[thread]?.history?.cancel() }
                // The daemon may stop during their turns, whose ends no notification reports.
                let running = state.conversation.conversation.subagents.filter { !$0.isFinished }
                state.infoRequested.subtract(running.compactMap(\.agentID))
            }
            state.withLock { $0.subscribing = true }
            removeRequests { _ in true }
            updateActivity { $0.reset(); return [] }
        case let .notification(method, params):
            let thread = Self.threadID(of: params)
            if thread == threadID, ThreadActivity.methods.contains(method) || method == "item/started" {
                state.withLock { $0.activityRevision += 1 }
            }
            if ThreadActivity.methods.contains(method) {
                var failure: Error?
                updateActivity { activity in
                    do {
                        return try activity.handle(method: method, params: params)
                    } catch {
                        failure = error
                        return []
                    }
                }
                if let failure {
                    client.log("codex: cannot read \(method) for the activity of \(threadID): \(failure)")
                    if thread == threadID { show(state.withLock { $0.conversation.unreadable(method, failure) }) }
                }
            }
            if let thread, thread != threadID, handleChild(thread, method, params) { return }
            guard thread == threadID || method == "account/rateLimits/updated" else { return }
            handleNotification(method, params)
        case let .request(id, method, params, connectionID):
            guard params["threadId"]?.stringValue == threadID else { return }
            state.withLock { state in
                // Nil only for a method outside `CodexClient.handledRequests`, which the client already declined.
                guard var pending = RequestMapper.request(
                    id: id, method: method, params: params, session: sessionID,
                    item: { id in state.conversation.items.first { $0.id == id } }, now: now()
                ) else { return }
                if pending.unreadable { client.log("codex: cannot read server request \(method); offering Deny") }
                pending.connectionID = connectionID
                pending.request.id = UUID().uuidString
                state.pending.append(pending)
                requestSubscribers.yield(Self.requests(state))
            }
        }
    }

    private func startAttach() {
        state.withLock { state in
            state.subscribing = true
            state.attach?.cancel()
            // A new thread can finish attaching synchronously and clear subscribing before this lock is taken.
            state.attach = Task { [weak self] in guard let self else { return }; await self.attach() }
        }
    }

    private static func threadID(of params: JSONValue) -> String? {
        params["threadId"]?.stringValue ?? params["thread"]?["id"]?.stringValue
    }

    private func handleNotification(_ method: String, _ params: JSONValue) {
        switch method {
        case "thread/settings/updated":
            guard let event = decode(WireThreadSettingsEvent.self, method, params) else { return }
            updateStatus { state in
                state.settingsRevision += 1
                state.settings = event.threadSettings
                if let cwd = event.threadSettings.cwd { state.status.currentDirectory = cwd }
                state.settingsSeeded = false
            }
        case "thread/tokenUsage/updated":
            guard let event = decode(WireTokenUsageEvent.self, method, params) else { return }
            updateStatus { state in
                state.usageRevision += 1
                if let limit = event.tokenUsage.modelContextWindow, limit > 0 { state.windowRevision += 1 }
                state.conversation.recordUsage(event)
                SettingsMapper.apply(event.tokenUsage, to: &state.status)
            }
        case "account/rateLimits/updated":
            guard let event = decode(WireRateLimitsEvent.self, method, params) else { return }
            updateStatus { SettingsMapper.apply(event.rateLimits, to: &$0.status) }
        case "serverRequest/resolved":
            // The request id is a JSON-RPC id (number or string); compared as sent, never decoded to one type.
            guard let requestID = params["requestId"], requestID != .null else {
                show(state.withLock { $0.conversation.unreadable(method, AgentError.invalidResponse("no requestId")) })
                return
            }
            let resolved = removeRequests { $0.rpcID == requestID }
            Task { [weak self] in await self?.restoreAutoReview(after: resolved) }
        case ApprovalReview.completed:
            // The conversation reports a review that does not decode.
            if let review = try? params.decode(ApprovalReview.self) {
                state.withLock { $0.denials.record(review) }
                Task { [weak self] in await self?.askUser(after: review) }
            }
        case "thread/queue/changed":
            Task { [weak self] in await self?.refreshQueue() }
            return
        case "thread/reverted":
            // The daemon unloads and reloads a reverted thread, which ends the subscription of this connection:
            // without a new `thread/resume`, settings changes no longer arrive.
            startAttach()
            return
        default:
            break
        }
        if method == "thread/name/updated" {
            updateStatus { $0.status.sessionName = params["threadName"]?.stringValue }
        }
        if method == "turn/completed", let turnID = params["turn"]?["id"]?.stringValue {
            state.withLock { if $0.userReviewedTurn == turnID { $0.userReviewedTurn = nil } }
            removeRequests { $0.turnID == turnID }
        }
        state.withLock { state in
            for update in state.conversation.handle(method: method, params: params) { conversationSubscribers.yield(update) }
            updateDirectoryActivity(&state)
            // The start notification changes activeTurnID before the first visible item arrives.
            if method == "turn/started" { conversationSubscribers.yield(.upsert([])) }
            if method == "turn/started" || method == "turn/completed" {
                state.turnRevision += 1
                state.startingTurnID = nil
                updateIdleTime(&state)
            }
            refreshAsyncRequests(&state)
            readSubagentThreads(&state)
        }
    }

    private func updateDirectoryActivity(_ state: inout State, older: Bool = false) {
        let before = state.status.recentDirectories
        state.conversation.applyActivity(to: &state.status, older: older)
        if state.status.recentDirectories != before { publishStatus(&state) }
    }

    private func updateIdleTime(_ state: inout State) {
        let idleSince = state.conversation.idleSince
        guard idleSince != state.status.idleSince else { return }
        state.status.idleSince = idleSince
        publishStatus(&state)
    }

    private func publishStatus(_ state: inout State) {
        state.status.capturedAt = now()
        if state.statusKnown { statusSubscribers.yield(state.status) }
    }

    /// Decodes a notification; a failure shows the `decode:<method>` warning and logs.
    private func decode<T: Decodable>(_ type: T.Type, _ method: String, _ params: JSONValue) -> T? {
        do {
            return try params.decode(type)
        } catch {
            client.log("codex: cannot read \(method): \(error)")
            show(state.withLock { $0.conversation.unreadable(method, error) })
            return nil
        }
    }

    private func show(_ update: ConversationUpdate) { conversationSubscribers.yield(update) }

    /// Applies and publishes an update of app-only items (`ThreadConversation.local`).
    func showLocal(_ update: ConversationUpdate) {
        state.withLock { state in
            state.conversation.local(update)
            conversationSubscribers.yield(update)
        }
    }

    /// Working directory and model ids the thread reports; nil and empty before its settings and the catalog arrive.
    var settingsContext: (directory: String?, models: [String]) {
        state.withLock { ($0.settings?.cwd, ($0.models ?? []).filter { $0.hidden != true }.map(\.model)) }
    }

    /// Shows `text` as the notice `problem:<id>`, or removes it when `text` is nil.
    private func problem(_ id: String, _ text: String?, kind: Notice.Kind = .apiError) {
        state.withLock { state in
            if let update = state.conversation.problem(id, text, kind: kind) { conversationSubscribers.yield(update) }
        }
    }

    /// Delay before retry number `attempt` (from 0): `retryDelay` doubling up to 16 times it.
    private func backoff(_ attempt: Int) -> Duration { retryDelay * (1 << min(attempt, 4)) }

    private func updateStatus(_ change: (inout State) -> Void) {
        state.withLock { state in
            change(&state)
            state.status.fastMode = state.settings.map { $0.serviceTier == "priority" }
            state.status.settings = state.settings.map { SettingsMapper.settings($0, models: state.models ?? []) } ?? []
            let model = state.status.setting(.model)?.current
            SettingsMapper.updateModel(model, previous: &state.contextModel, in: &state.status)
            publishStatus(&state)
        }
    }

    /// Applies `change` to the activity, publishes a changed phase and performs the lookups `change` returns.
    private func updateActivity(_ change: (inout ThreadActivity) -> [ThreadActivity.Lookup]) {
        let lookups = state.withLock { state in
            let before = state.activity.phase
            let waited = state.activity.awaitsUser
            let reads = change(&state.activity)
            let phase = state.activity.phase
            if phase != before || waited != state.activity.awaitsUser {
                state.status.phase = phase
                state.status.capturedAt = now()
                if state.statusKnown { statusSubscribers.yield(state.status) }
            }
            for update in state.conversation.activeSubagents(state.activity.workingSubagents) {
                conversationSubscribers.yield(update)
            }
            return reads
        }
        for lookup in lookups {
            Task { [weak self] in await self?.perform(lookup) }
        }
    }

    /// Performs one lookup of the activity, retried with backoff (`withRetries`).
    private func perform(_ lookup: ThreadActivity.Lookup) async {
        switch lookup {
        case let .parent(thread):
            let parent = await withRetries("looking up the parent of thread \(thread)") { try await self.readThread(thread).parentThreadId }
            if let parent {
                updateActivity { $0.parent(parent, of: thread) }
            } else {
                updateActivity { $0.lookupFailed(thread); return [] }
            }
        case let .status(thread):
            let read = await withRetries("reading thread \(thread) for subagent activity") { try await self.readThread(thread) }
            updateActivity { $0.readStatus(thread, read?.status); return [] }
        }
    }

    /// `thread/read` of `thread`.
    private func readThread(_ thread: String, timeout: Duration? = nil) async throws -> WireThread {
        guard let read = try await client.request("thread/read", ["threadId": .string(thread)], timeout: timeout)["thread"] else {
            throw AgentError.invalidResponse("thread/read returned no thread")
        }
        return try read.decode(WireThread.self)
    }

    /// Runs `body` until it succeeds, at most `retryLimit` times with backoff, logging each failure as `what` failed;
    /// nil after the last failure, on cancellation and once the client stopped.
    private func withRetries<T: Sendable>(_ what: String, _ body: () async throws -> T) async -> T? {
        for attempt in 0..<Self.retryLimit {
            do {
                return try await body()
            } catch is CancellationError {
                return nil
            } catch {
                client.log("codex: \(what) failed: \(CodexClient.reason(error))")
                guard !client.isStopped, attempt + 1 < Self.retryLimit,
                      (try? await Task.sleep(for: backoff(attempt))) != nil else { return nil }
            }
        }
        return nil
    }

    /// Removes the matching requests and returns them.
    @discardableResult
    private func removeRequests(where match: (PendingRequest) -> Bool) -> [PendingRequest] {
        state.withLock { state in
            let removed = state.pending.filter(match)
            guard !removed.isEmpty else { return [] }
            state.pending.removeAll(where: match)
            requestSubscribers.yield(Self.requests(state))
            return removed
        }
    }

    // MARK: Attach

    /// Attaches until it succeeds, `retryLimit` attempts failed, or the connection drops (cancellation).
    private func attach() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await attachOnce()
                return
            } catch is CancellationError {
                return
            } catch {
                let reason = CodexClient.reason(error)
                client.log("codex: attaching thread \(threadID) failed: \(reason)")
                guard !client.isStopped else { return }
                if attempt + 1 >= Self.retryLimit {
                    conversationSubscribers.finish(throwing: AgentError.rejected("Couldn’t open Codex thread: " + reason))
                    return
                }
                problem("attach", "Flock could not open this Codex thread: \(reason). Retrying.")
                guard (try? await Task.sleep(for: backoff(attempt))) != nil else { return }
                attempt += 1
            }
        }
    }

    private func attachOnce() async throws {
        var loaded: Set<String> = []
        // thread/start already subscribed the creator. No rollout exists until the first turn.
        let (started, usageRevision, windowRevision) = state.withLock { state in
            defer { state.started = nil }
            return (state.started, state.usageRevision, state.windowRevision)
        }
        let resume: WireResumeResult
        var loads = false
        if let started {
            resume = started
            loads = true
        } else {
            do { loads = try await !loadedThreadIDs().contains(threadID) }
            catch { client.log("codex: listing loaded threads failed: \(error)") }
            resume = try await resumeWhenRecorded()
            // A child already running at reconnect may send no activity until it finishes.
            do { loaded = try await loadedThreadIDs() }
            catch { client.log("codex: listing loaded threads failed: \(error)") }
        }
        try Task.checkCancellation()
        state.withLock { $0.subscribing = false }
        problem("attach", nil)
        if loads { configured() }
        // `thread/queue/changed` reaches subscribed clients only, so the queue may have changed before the subscription.
        Task { [weak self] in await self?.refreshQueue() }
        updateActivity { activity in
            activity.rootStatus(resume.thread.status)
            return activity.loaded(loaded)
        }
        updateStatus { state in
            // Usage for the resumed model can arrive before the loaded-thread lookup finishes.
            if state.windowRevision != windowRevision { state.contextModel = nil }
            state.settings = resume.settings
            state.settingsSeeded = false
            state.status.currentDirectory = resume.cwd ?? resume.thread.cwd
            state.status.sessionName = resume.thread.name
            state.statusKnown = true
        }
        state.withLock { $0.rolloutPath = resume.thread.path }
        if started == nil, let path = resume.thread.path {
            await restoreContext(from: path, revision: usageRevision)
            try Task.checkCancellation()
        }
        let provider = resume.modelProvider ?? resume.thread.modelProvider
        let catalog = Task { [weak self] in
            guard let self else { return }
            await self.loadCatalog(provider: provider)
        }
        state.withLock { state in
            state.catalog?.cancel()
            state.catalog = catalog
        }
        if let name = resume.thread.name { handleNotification("thread/name/updated", ["threadId": .string(threadID), "threadName": .string(name)]) }
        if started == nil {
            await loadHistory(path: resume.thread.path)
        } else {
            state.withLock { state in
                for update in state.conversation.loadHistory([], isComplete: true) {
                    conversationSubscribers.yield(update)
                }
            }
        }
    }

    private func restoreContext(from path: String, revision: Int) async {
        let (current, model) = state.withLock { ($0.usageRevision, $0.contextModel) }
        guard current == revision else { return }
        let saved = await Task.detached(priority: .utility) { () -> (tokens: Int, window: Int?)? in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
            return RolloutTail.latestContext(in: data, model: model)
        }.value
        guard let saved, !Task.isCancelled else { return }
        state.withLock { state in
            guard state.usageRevision == revision, state.contextModel == model else { return }
            SettingsMapper.updateContext(tokens: saved.tokens, window: saved.window, in: &state.status)
            publishStatus(&state)
        }
    }

    /// Loads the model catalog and rate limits, retrying each with backoff until it arrives.
    private func loadCatalog(provider: String?) async {
        async let models: Void = retrying("models", what: "the Codex model list", kind: .warning) {
            let models = try await self.modelList(provider: provider)
            try Task.checkCancellation()
            self.updateStatus { $0.models = models }
        }
        async let limits: Void = retrying("limits", what: "the Codex rate limits", kind: .warning) {
            let reply: JSONValue
            do {
                reply = try await self.client.request("account/rateLimits/read")
            } catch let error as CodexServerError {
                // An account without rate limits (API key, no ChatGPT login) is refused; nothing to show or retry.
                self.client.log("codex: no rate limits for thread \(self.threadID): \(error.message)")
                return
            }
            let limits = try reply.decode(WireRateLimitsEvent.self)
            self.updateStatus { SettingsMapper.apply(limits.rateLimits, to: &$0.status) }
        }
        _ = await (models, limits)
    }

    /// Runs `body` until it succeeds or the task is cancelled; each failure shows as the notice `problem:<id>`.
    private func retrying(_ id: String, what: String, kind: Notice.Kind, _ body: @Sendable () async throws -> Void) async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await body()
                problem(id, nil)
                return
            } catch is CancellationError {
                return
            } catch {
                let reason = CodexClient.reason(error)
                client.log("codex: loading \(what) of \(threadID) failed: \(reason)")
                guard !client.isStopped else { return }
                problem(id, "Flock could not load \(what): \(reason). Retrying.", kind: kind)
                guard (try? await Task.sleep(for: backoff(attempt))) != nil else { return }
                attempt += 1
            }
        }
    }

    private func loadedThreadIDs() async throws -> Set<String> {
        var ids: Set<String> = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await client.request("thread/loaded/list", .object(params)).decode(WirePage<String>.self)
            ids.formUnion(page.data)
            cursor = page.nextCursor
        } while cursor != nil
        return ids
    }

    private func resumeWhenRecorded() async throws -> WireResumeResult {
        var announcedEmpty = false
        while true {
            do {
                let params: [String: JSONValue] = ["threadId": .string(threadID), "excludeTurns": true]
                let result = try await client.requestThread("thread/resume", params, roots: workspaceRoots)
                return try result.decode(WireResumeResult.self)
            } catch let error as CodexServerError where error.isMissingRollout && workspaceRoots.isEmpty {
                if !announcedEmpty {
                    announcedEmpty = true
                    // Until the first prompt records the thread, nothing can subscribe; that prompt must not wait.
                    state.withLock { $0.subscribing = false }
                    state.withLock { state in
                        for update in state.conversation.loadHistory([], isComplete: true) { conversationSubscribers.yield(update) }
                        refreshAsyncRequests(&state)
                    }
                    await seedStatusReportingFailure()
                }
                try await Task.sleep(for: retryDelay)
            }
        }
    }

    /// `seedStatusFromThread`, showing a failure as the notice `problem:status`.
    private func seedStatusReportingFailure() async {
        do {
            try await seedStatusFromThread()
            problem("status", nil)
        } catch {
            let reason = CodexClient.reason(error)
            client.log("codex: reading thread \(threadID) failed: \(reason)")
            problem("status", "Flock could not read the settings of this Codex thread: \(reason).", kind: .warning)
        }
    }

    /// Status of a loaded thread that cannot be resumed yet; settings a notification already reported stay, seeded
    /// settings are replaced. A failed model list keeps the models known so far and shows `problem:models`.
    private func seedStatusFromThread() async throws {
        guard let thread = try await client.request("thread/read", ["threadId": .string(threadID)])["thread"]?
            .decode(WireThread.self) else { throw AgentError.invalidResponse("thread/read returned no thread") }
        var models: [WireModel]?
        do {
            models = try await modelList(provider: thread.modelProvider)
            problem("models", nil)
        } catch {
            problem("models", "Flock could not load the Codex model list: \(CodexClient.reason(error)).", kind: .warning)
        }
        updateStatus { state in
            if state.settings == nil || state.settingsSeeded {
                state.settings = WireThreadSettings(
                    serviceTier: state.settings?.serviceTier, cwd: thread.cwd, model: thread.model, effort: thread.reasoningEffort
                )
                state.settingsSeeded = true
            }
            if let models { state.models = models }
            state.status.currentDirectory = state.status.currentDirectory ?? thread.cwd
            state.status.sessionName = state.status.sessionName ?? thread.name
            state.statusKnown = true
        }
        updateActivity { $0.rootStatus(thread.status); return [] }
    }

    private func modelList(provider: String?) async throws -> [WireModel] {
        var models: [WireModel] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = ["includeHidden": true]
            if let cursor { params["cursor"] = .string(cursor) }
            if let provider { params["modelProvider"] = .string(provider) }
            let page = try await client.request("model/list", .object(params)).decode(WirePage<WireModel>.self)
            models += page.data
            cursor = page.nextCursor
        } while cursor != nil
        return models
    }

    @concurrent private func savedUsage(path: String?) async -> [String: TurnUsage] {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return [:] }
        return RolloutTail.turnUsage(in: data, thread: threadID)
    }

    /// Pages turns newest first; each page yields a `.reset` with everything known so far. A failed page shows
    /// `problem:history` and is requested again with backoff.
    private func loadHistory(path: String?) async {
        async let usage = savedUsage(path: path)
        state.withLock { state in
            for update in state.conversation.clear() { conversationSubscribers.yield(update) }
            if state.status.recentDirectories != nil {
                state.status.clearActivity()
                publishStatus(&state)
            }
        }
        var cursor: String?
        var attempt = 0
        while !Task.isCancelled {
            var params: [String: JSONValue] = [
                "threadId": .string(threadID), "sortDirection": "desc", "itemsView": "full",
                "limit": .int(Self.historyPageSize),
            ]
            if let cursor { params["cursor"] = .string(cursor) }
            let page: WirePage<WireTurn>
            do {
                page = try await client.request("thread/turns/list", .object(params)).decode(WirePage<WireTurn>.self)
            } catch {
                let reason = CodexClient.reason(error)
                client.log("codex: loading history of \(threadID) failed: \(reason)")
                guard !client.isStopped else { return }
                problem("history", "Flock could not load the history of this Codex thread: \(reason). Retrying.")
                guard (try? await Task.sleep(for: backoff(attempt))) != nil else { return }
                attempt += 1
                continue
            }
            guard !Task.isCancelled else { return }
            attempt = 0
            cursor = page.nextCursor
            state.withLock { state in
                for update in state.conversation.loadHistory(page.data, isComplete: page.nextCursor == nil) {
                    conversationSubscribers.yield(update)
                }
                refreshAsyncRequests(&state)
                readSubagentThreads(&state)
                updateDirectoryActivity(&state, older: true)
                updateIdleTime(&state)
            }
            updateActivity { $0.rootTurns(page.data); return [] }
            problem("history", nil)
            if cursor == nil {
                let saved = await usage
                guard !Task.isCancelled else { return }
                state.withLock { state in
                    if let update = state.conversation.restoreUsage(saved) { conversationSubscribers.yield(update) }
                }
                _ = await withRetries("listing background terminals of \(threadID)") { try await self.refreshTerminals() }
                return
            }
        }
    }
}

extension CodexThreadCore {
    /// Codex v2 subagent threads reject direct messages.
    package static let liveCapabilities: AgentCapabilities = [
        .interrupt, .queuedPrompts, .sendNow, .imagesInPrompt, .liveText, .rewind, .compaction, .backgroundShells, .stopBackgroundShells,
        .subagents, .interruptSubagent, .slashCommands,
    ]
}
