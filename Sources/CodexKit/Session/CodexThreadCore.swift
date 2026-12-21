import AgentKit
import Foundation
import HerdrKit
import Synchronization

/// Live state of one Codex thread. Native owners can load a saved thread after a daemon restart.
/// Terminal followers leave loading to the terminal client to avoid competing writers.
///
/// Contract:
/// - A terminal follower attaches on each connection: checks that the thread is loaded, resumes it with `excludeTurns`, reads settings,
///   models and rate limits, and pages history newest first. A thread the daemon does not hold belongs to a TUI outside
///   the daemon or to a TUI that lost a restarted daemon, and resuming it would load it headless beside that TUI: the
///   core reports it through `unloaded` and waits. Once the daemon loads the thread (`thread/started`, or a status
///   other than `notLoaded`), it attaches again.
/// - Status shows from the `thread/resume` result (settings, directory, name) and the token usage the daemon sends
///   after it, before the model catalog and rate limits arrive.
/// - A thread without rollout yet (TUI before its first prompt) shows as an empty, complete conversation, with status
///   from `thread/read` (model, effort, directory, read again after each setting the app changes, since no
///   notification reaches an unsubscribed client), and is resumed again with backoff.
/// - Live notifications apply while history loads; items keep their ids across pages and reconnects.
/// - A prompt waits for the attach to subscribe the connection (at most `subscribeWait`; not while the thread is
///   unloaded or unrecorded): the daemon sends the items of a turn to subscribed clients only, so a prompt sent right
///   after a launch would start a turn the chat never shows.
/// - `thread/reverted` reports the text prompts known before it (`reverted`) and attaches again: the daemon reloads a
///   reverted thread, which ends the subscription.
/// - A disconnect withdraws pending requests; the next connection attaches again from scratch.
/// - Failures reach the chat as notices with stable ids (`problem:attach`, `problem:history`, `problem:models`,
///   `problem:limits`, `problem:status`, `decode:<method>`) carrying the reason; attach, history pages and the catalog
///   retry with backoff until the client stops, and the notice leaves on success. A refused `account/rateLimits/read`
///   (an account without rate limits) is no problem and is not retried. Reads beside them (subagent threads, activity
///   lookups, background shells, subagent history pages) retry with backoff up to `retryLimit` attempts, logging each
///   failure.
/// - Every server request of the thread reaches `requests()`; one HerdrView cannot render offers only Deny.
/// - `SessionStatus.phase` follows `ThreadActivity` over the notifications of the thread and of every other thread
///   (subagent threads), looking up the parents of unknown threads in the `CodexThreadLineage` shared by the cores of
///   the connection, and the status of a found descendant with `thread/read`; nil before the first attach and after a
///   disconnect, until the next attach. An activity notification that does not decode logs, and for this thread shows
///   `decode:<method>`.
/// - Prompts (`send`, skills, `/plan <prompt>`) start a turn while none runs. Native prompts steer a turn
///   waiting for subagents. Other prompts sent during a turn wait in the server queue of the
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
///   running turn shows although `thread/turns/list` returns its items only once the turn ends. `subagentConversation`
///   and `subagentProgress` also load the history of the subagent thread, again after each of its turns and after a
///   reconnect; a failed page shows `problem:history` in the subagent conversation and is retried with backoff,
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
        var progress = SubagentProgress()
        /// A conversation or progress stream asked for the history; it reloads after each turn and reconnect.
        var historyRequested = false
        var history: Task<Void, Never>?
        let subscribers = Subscribers<ConversationUpdate>()
        let progressSubscribers = Subscribers<SubagentProgress>()
    }

    private struct State {
        // The turn/start response can precede turn/started. Only use the response until the next turn event.
        var turnRevision = 0
        var startingTurnID: String?
        var conversation: ThreadConversation
        var started: WireResumeResult?
        var settings: WireThreadSettings?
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
        var activity: ThreadActivity
        /// Async questions still open, from the conversation (`AsyncQuestions.pending`).
        var asyncRequests: [AgentRequest] = []
        /// Async question ids answered or dismissed in this app; left out of `asyncRequests` before the reply arrives.
        var settledQuestions: Set<String> = []
        var pump: Task<Void, Never>?
        var attach: Task<Void, Never>?
        /// Loads models and rate limits until both arrive; runs beside the history.
        var catalog: Task<Void, Never>?
        /// The last attach found the thread unloaded, or an attach has not checked yet; a load of the thread attaches
        /// (again), so a load announced while the check runs is not lost.
        var awaitingLoad = false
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
    private let native: Bool
    private var applicationName: String { native ? "Flock" : "HerdrView" }
    let sessionID: AgentSessionID
    private let client: CodexClient
    private let lineage: CodexThreadLineage
    private let retryDelay: Duration
    private let now: @Sendable () -> Date
    private let unloaded: @Sendable (String) -> Void
    private let reverted: @Sendable (String, [(id: String, text: String)]) -> Void
    /// Receives the ids of async questions dismissed in the app, to keep beyond the core.
    private let dismissed: @Sendable (Set<String>) -> Void
    private let state: Mutex<State>
    private let conversationSubscribers = Subscribers<ConversationUpdate>()
    private let statusSubscribers = Subscribers<SessionStatus>()
    private let requestSubscribers = Subscribers<[AgentRequest]>()
    /// Streams of subagents without a thread yet; they wait silently.
    private let unreportedSubagents = Subscribers<ConversationUpdate>()
    /// Skills of the latest `skills/list`, for routing `/<skill>` (`CodexThreadCore+Commands`).
    let skillCache = Mutex<[CodexSkill]?>(nil)

    static let historyPageSize = 20
    /// Attempts of a bounded retry (`withRetries`, subagent history) before it gives up.
    static let retryLimit = 5
    /// Longest wait of a prompt for the attach to subscribe the connection; the prompt goes out after it regardless.
    static let subscribeWait: Duration = .seconds(5)

    init(
        threadID: String, client: CodexClient, native: Bool = false, started: WireResumeResult? = nil,
        lineage: CodexThreadLineage? = nil, retryDelay: Duration = .seconds(2),
        now: @escaping @Sendable () -> Date = Date.init, unloaded: @escaping @Sendable (String) -> Void = { _ in },
        reverted: @escaping @Sendable (String, [(id: String, text: String)]) -> Void = { _, _ in },
        dismissedQuestions: Set<String> = [], dismissed: @escaping @Sendable (Set<String>) -> Void = { _ in }
    ) {
        self.threadID = threadID
        self.native = native
        sessionID = AgentSessionID(kind: .codex, value: threadID)
        self.client = client
        self.lineage = lineage ?? CodexThreadLineage(client: client)
        self.retryDelay = retryDelay
        self.now = now
        self.unloaded = unloaded
        self.reverted = reverted
        self.dismissed = dismissed
        var state = State(conversation: ThreadConversation(now: now), activity: ThreadActivity(rootThreadID: threadID))
        state.started = started
        state.settledQuestions = dismissedQuestions
        self.state = Mutex(state)
    }

    deinit {
        let (tasks, children) = state.withLock { ([$0.pump, $0.attach, $0.catalog], Array($0.children.values)) }
        for task in tasks + children.map(\.history) { task?.cancel() }
        conversationSubscribers.finish()
        statusSubscribers.finish()
        requestSubscribers.finish()
        unreportedSubagents.finish()
        for child in children {
            child.subscribers.finish()
            child.progressSubscribers.finish()
        }
    }

    // MARK: Streams

    package func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        start()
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

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        start()
        guard let thread = subagent.agentID else { return unreportedSubagents.stream() }
        let (stream, load) = state.withLock { state in
            let load = requestHistory(of: thread, &state)
            let child = state.children[thread]!
            let conversation = child.conversation.conversation
            var initial: [ConversationUpdate] = [.reset(conversation.items, isComplete: conversation.isComplete)]
            if !conversation.subagents.isEmpty { initial.append(.subagents(conversation.subagents)) }
            return (child.subscribers.stream(initial: initial), load)
        }
        if load { loadChildHistory(thread) }
        return stream
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        start()
        guard let thread = subagent.agentID else { return AsyncThrowingStream { $0.finish() } }
        let (stream, load) = state.withLock { state in
            let load = requestHistory(of: thread, &state)
            let child = state.children[thread]!
            return (child.progressSubscribers.stream(initial: [child.progress]), load)
        }
        if load { loadChildHistory(thread) }
        return stream
    }

    /// Stops the running turn of the subagent thread; the turn from its notifications, else from its newest turn.
    package func interrupt(subagent: Subagent) async throws {
        guard let thread = subagent.agentID else { throw AgentError.unavailable("Codex has not reported the subagent thread yet") }
        var turnID = state.withLock { $0.children[thread]?.conversation.activeTurnID }
        if turnID == nil {
            let page = try await call(
                "thread/turns/list", ["threadId": .string(thread), "sortDirection": "desc", "itemsView": "summary", "limit": 1]
            ).decode(WirePage<WireTurn>.self)
            turnID = page.data.first { $0.status == "inProgress" }?.id
        }
        guard let turnID else { return }
        _ = try await call("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turnID)])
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
            let updates = state.children[thread]!.conversation.handle(method: method, params: params)
            if method == "thread/tokenUsage/updated" {
                do {
                    let usage = try params.decode(WireTokenUsageEvent.self)
                    state.children[thread]!.contextTokens = usage.tokenUsage.last.totalTokens
                } catch {
                    client.log("codex: cannot read \(method) of subagent thread \(thread): \(error)")
                }
            }
            let subscribers = state.children[thread]!.subscribers
            for update in updates { subscribers.yield(update) }
            publishProgress(&state.children[thread]!)
            if method == "turn/started" || method == "turn/completed" {
                // `turn/interrupt` on the child ends its turn without a root `subAgentActivity` item.
                let interrupted = method == "turn/completed" && params["turn"]?["status"]?.stringValue == "interrupted"
                for update in state.conversation.subagentTurn(thread, interrupted: interrupted) { conversationSubscribers.yield(update) }
            }
            if method == "turn/completed" { publishReport(thread, &state) }
            return method == "turn/completed" && state.children[thread]!.historyRequested
        }
        guard let reload else { return false }
        if reload { loadChildHistory(thread) }
        return true
    }

    /// Publishes the progress of `child` when it changed.
    private func publishProgress(_ child: inout Child) {
        let tools = child.conversation.items.compactMap(\.tool)
        let progress = SubagentProgress(
            toolCount: tools.count, lastTool: tools.last.map(SubagentProgress.Tool.init),
            contextTokens: child.contextTokens
        )
        guard progress != child.progress else { return }
        child.progress = progress
        child.progressSubscribers.yield(progress)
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
                        child.conversation.loadHistory(page.data, isComplete: page.nextCursor == nil)
                            + [child.conversation.problem("history", nil)].compactMap(\.self)
                    }
                    if cursor == nil { return }
                } catch {
                    let reason = CodexClient.reason(error)
                    client.log("codex: loading history of subagent thread \(thread) failed: \(reason)")
                    guard !client.isStopped else { return }
                    attempt += 1
                    let final = attempt >= Self.retryLimit
                    let text = "HerdrView could not load the history of this subagent: \(reason)." + (final ? "" : " Retrying.")
                    updateChild(thread) { child in [child.conversation.problem("history", text)].compactMap(\.self) }
                    guard !final, (try? await Task.sleep(for: backoff(attempt - 1))) != nil else { return }
                }
            }
        }
        state.withLock { state in
            state.children[thread]?.history?.cancel()
            state.children[thread]?.history = task
        }
    }

    /// Applies `change` to the child of `thread` and publishes its updates, progress and report.
    private func updateChild(_ thread: String, _ change: (inout Child) -> [ConversationUpdate]) {
        state.withLock { state in
            guard state.children[thread] != nil else { return }
            // Mutated in place: a copy of the child would copy its item array on every page.
            let updates = change(&state.children[thread]!)
            let subscribers = state.children[thread]!.subscribers
            for update in updates { subscribers.yield(update) }
            publishProgress(&state.children[thread]!)
            publishReport(thread, &state)
        }
    }

    /// Gives the subagent card of `thread` the closing message of the latest ended turn of its child conversation.
    private func publishReport(_ thread: String, _ state: inout State) {
        guard let report = state.children[thread]?.conversation.report else { return }
        for update in state.conversation.subagentReport(thread, report) { conversationSubscribers.yield(update) }
    }

    /// Report of a subagent thread no notification of this connection covered: from its newest turn.
    private func loadReport(of thread: String) async {
        do {
            let page = try await client.request(
                "thread/turns/list", ["threadId": .string(thread), "sortDirection": "desc", "itemsView": "full", "limit": 1]
            ).decode(WirePage<WireTurn>.self)
            var history = ThreadConversation(now: now)
            _ = history.loadHistory(page.data, isComplete: false)
            state.withLock { state in
                for update in state.conversation.subagentReport(thread, history.report) { conversationSubscribers.yield(update) }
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

    /// Item id and text of each user prompt without attachments, oldest first: what a chat draft can take over.
    var textPrompts: [(id: String, text: String)] {
        state.withLock { state in
            state.conversation.items.compactMap { item in
                guard case let .userPrompt(prompt) = item.content, !prompt.hasAttachments
                else { return nil }
                return (item.id, prompt.text)
            }
        }
    }

    package func send(_ prompt: PromptSubmission) async throws {
        start()
        try await startOrQueue(input: input(prompt), clientID: prompt.clientID)
    }

    private func input(_ prompt: PromptSubmission) async throws -> [JSONValue] {
        guard prompt.files.allSatisfy(\.isFileURL) else { throw AgentError.invalidResponse("Choose a local file.") }
        if native, prompt.files.contains(where: { Self.mediaExtensions.contains($0.pathExtension.lowercased()) }) {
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
            guard native else { return nil }
            let model = state.status.setting(.model)?.current
            return state.models?.first { $0.model == model }?.inputModalities
        }
        var input: [JSONValue] = []
        var lines = [prompt.text]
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

    /// Native prompts steer a turn waiting on subagents without flushing earlier queued prompts.
    func startOrQueue(input: [JSONValue], clientID: String) async throws {
        try await awaitSubscription()
        let (turnID, path) = state.withLock { ($0.conversation.activeTurnID, $0.rolloutPath) }
        if native, let turnID, let path,
           let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
           RolloutParser.waitingForSubagents(in: data, turnID: turnID), activeTurnID == turnID {
            return try await steer(input: input, clientID: clientID, turnID: turnID)
        }
        guard activeTurnID != nil else {
            let revision = state.withLock { $0.turnRevision }
            let response = try await call("turn/start", [
                "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
            ])
            if native, let turn = response["turn"], turn["status"] == "inProgress" {
                state.withLock { state in
                    if state.turnRevision == revision { state.startingTurnID = turn["id"]?.stringValue }
                }
            }
            return
        }
        let added = try await call("thread/queue/add", [
            "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
        ])
        // The turn ended meanwhile: the daemon starts the entry unless that turn was interrupted.
        if activeTurnID == nil, let entry = added["queuedSubmission"]?["id"]?.stringValue {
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
    }

    /// Starts a turn with `input`, or steers the running one (send now, and answers to async questions, which belong to
    /// the running turn); first waits for the subscription like `startOrQueue`.
    func startOrSteer(input: [JSONValue], clientID: String) async throws {
        try await awaitSubscription()
        if let turnID = activeTurnID {
            try await steer(input: input, clientID: clientID, turnID: turnID)
        } else {
            _ = try await call("turn/start", [
                "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
            ])
        }
    }

    private func steer(input: [JSONValue], clientID: String, turnID: String) async throws {
        _ = try await call("turn/steer", [
            "threadId": .string(threadID), "input": .array(input), "clientUserMessageId": .string(clientID),
            "expectedTurnId": .string(turnID),
        ])
    }

    package func interrupt() async throws {
        guard let turnID = state.withLock({ $0.conversation.activeTurnID ?? $0.startingTurnID }) else { return }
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
                texts.flatMap { $0.components(separatedBy: "\n") }.map(Self.normalizedPromptText)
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

    package func cycleCollaborationMode() async throws -> String {
        let current = state.withLock { $0.settings?.collaborationMode?.mode }
        let next = current == "plan" ? "default" : "plan"
        try await setSetting(SettingsMapper.collaboration, to: next)
        return next
    }

    package func setSetting(_ setting: AgentSettingID, to value: String) async throws {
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
        guard let pending = state.withLock({ $0.pending.first { $0.request.id == requestID } }) else {
            throw AgentError.requestGone(id: requestID)
        }
        let result = try RequestMapper.reply(to: pending, with: response)
        guard let connectionID = pending.connectionID else { throw AgentError.requestGone(id: requestID) }
        try await client.respond(to: pending.rpcID, result: result, on: connectionID)
        removeRequests { $0.connectionID == connectionID && $0.request.id == requestID }
        return .accepted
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

    /// Server requests and async questions, oldest first.
    private static func requests(_ state: State) -> [AgentRequest] {
        let all = state.pending.map(\.request) + state.asyncRequests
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

    package func compact() async throws {
        _ = try await call("thread/compact/start", ["threadId": .string(threadID)])
    }

    package func stopBackgroundShell(_ id: BackgroundShell.ID) async throws {
        guard let process = state.withLock({ $0.conversation.processID(ofShell: id) }) else {
            throw AgentError.invalidResponse("no process known for shell \(id)")
        }
        if try await terminate(process) {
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
    private func terminate(_ process: String) async throws -> Bool {
        let reply = try await call(
            "thread/backgroundTerminals/terminate", ["threadId": .string(threadID), "processId": .string(process)]
        )
        return reply["terminated"]?.boolValue ?? false
    }

    /// Reads every running unified-exec process of the thread into the shell list.
    private func refreshTerminals() async throws {
        var terminals: [WireBackgroundTerminal] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = ["threadId": .string(threadID)]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await call("thread/backgroundTerminals/list", .object(params)).decode(WirePage<WireBackgroundTerminal>.self)
            terminals += page.data
            cursor = page.nextCursor
        } while cursor != nil
        let missing = state.withLock { $0.conversation.unplacedShells(terminals) }
        let origins = missing.isEmpty ? [:] : await shellOrigins(missing)
        state.withLock { state in
            for update in state.conversation.listed(terminals, origins: origins) { conversationSubscribers.yield(update) }
            updateCommandDirectory(&state)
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
                if native { state.models = nil }
                for thread in state.children.keys { state.children[thread]?.history?.cancel() }
            }
            state.withLock { $0.subscribing = true }
            removeRequests { _ in true }
            updateActivity { $0.reset(); return [] }
        case let .notification(method, params):
            let thread = Self.threadID(of: params)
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
            if Self.loads(method, params), state.withLock({ $0.awaitingLoad }) { startAttach() }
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
                if native { pending.request.id = UUID().uuidString }
                state.pending.append(pending)
                requestSubscribers.yield(Self.requests(state))
            }
        }
    }

    /// The notification tells that the daemon holds the thread now.
    private static func loads(_ method: String, _ params: JSONValue) -> Bool {
        switch method {
        case "thread/started": true
        case "thread/status/changed": params["status"]?["type"]?.stringValue.map { $0 != "notLoaded" } ?? false
        default: false
        }
    }

    private func startAttach() {
        state.withLock { state in
            state.awaitingLoad = !native
            state.subscribing = true
            state.attach?.cancel()
            // A native thread can finish attaching synchronously and clear subscribing before this lock is taken.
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
                state.settings = event.threadSettings
                state.settingsSeeded = false
            }
        case "thread/tokenUsage/updated":
            guard let event = decode(WireTokenUsageEvent.self, method, params) else { return }
            updateStatus { state in
                state.usageRevision += 1
                if let limit = event.tokenUsage.modelContextWindow, limit > 0 { state.windowRevision += 1 }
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
            removeRequests { $0.rpcID == requestID }
        case "thread/queue/changed":
            Task { [weak self] in await self?.refreshQueue() }
            return
        case "thread/reverted":
            // The TUI prefills its composer with the prompt the rewind dropped; the reload drops it from the items.
            reverted(threadID, textPrompts)
            // The daemon unloads and reloads a reverted thread, which ends the subscription of this connection:
            // without a new `thread/resume`, settings changes (Shift+Tab in the TUI) no longer arrive.
            startAttach()
            return
        default:
            break
        }
        if method == "thread/name/updated" {
            updateStatus { $0.status.sessionName = params["threadName"]?.stringValue }
        }
        if method == "turn/completed", let turnID = params["turn"]?["id"]?.stringValue {
            removeRequests { $0.turnID == turnID }
        }
        state.withLock { state in
            for update in state.conversation.handle(method: method, params: params) { conversationSubscribers.yield(update) }
            updateCommandDirectory(&state)
            // The start notification changes activeTurnID before the first visible item arrives.
            if native && method == "turn/started" { conversationSubscribers.yield(.upsert([])) }
            if method == "turn/started" || method == "turn/completed" {
                state.turnRevision += 1
                state.startingTurnID = nil
                updateIdleTime(&state)
            }
            refreshAsyncRequests(&state)
            readSubagentThreads(&state)
        }
    }

    private func updateCommandDirectory(_ state: inout State) {
        guard native, let path = state.conversation.commandDirectory, path != state.status.currentDirectory else { return }
        state.status.currentDirectory = path
        publishStatus(&state)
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
            let parent = await withRetries("looking up the parent of thread \(thread)") { try await self.lineage.parent(of: thread) }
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
    private func readThread(_ thread: String) async throws -> WireThread {
        guard let read = try await client.request("thread/read", ["threadId": .string(thread)])["thread"] else {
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

    private func removeRequests(where match: (PendingRequest) -> Bool) {
        state.withLock { state in
            let count = state.pending.count
            state.pending.removeAll(where: match)
            guard state.pending.count != count else { return }
            requestSubscribers.yield(Self.requests(state))
        }
    }

    // MARK: Attach

    /// Attaches until it succeeds, the thread turns out unloaded, or the connection drops (cancellation).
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
                if native && attempt + 1 >= Self.retryLimit {
                    conversationSubscribers.finish(throwing: AgentError.rejected("Couldn’t open Codex thread: " + reason))
                    return
                }
                problem("attach", "\(applicationName) could not open this Codex thread: \(reason). Retrying.")
                guard (try? await Task.sleep(for: backoff(attempt))) != nil else { return }
                attempt += 1
            }
        }
    }

    private func attachOnce() async throws {
        var loaded: Set<String> = native ? [] : try await loadedThreadIDs()
        if !native {
            try Task.checkCancellation()
            guard loaded.contains(threadID) else {
                state.withLock { $0.subscribing = false }
                problem("attach", nil)
                unloaded(threadID)
                return
            }
            state.withLock { $0.awaitingLoad = false }
        }
        // thread/start already subscribed the creator. No rollout exists until the first turn.
        let (started, usageRevision, windowRevision) = state.withLock { state in
            defer { state.started = nil }
            return (state.started, state.usageRevision, state.windowRevision)
        }
        let resume: WireResumeResult
        if let started {
            resume = started
        } else {
            resume = try await resumeWhenRecorded()
            // A child already running at reconnect may send no activity until it finishes.
            if native {
                do { loaded = try await loadedThreadIDs() }
                catch { client.log("codex: listing loaded threads failed: \(error)") }
            }
        }
        try Task.checkCancellation()
        state.withLock { $0.subscribing = false }
        problem("attach", nil)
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
        if native, started == nil, let path = resume.thread.path {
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
            await loadHistory(clearing: true)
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
            return RolloutParser.latestContext(in: data, model: model)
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
                problem(id, "\(applicationName) could not load \(what): \(reason). Retrying.", kind: kind)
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
                let result = try await client.request("thread/resume", ["threadId": .string(threadID), "excludeTurns": true])
                return try result.decode(WireResumeResult.self)
            } catch let error as CodexServerError where error.isMissingRollout {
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
            problem("status", "\(applicationName) could not read the settings of this Codex thread: \(reason).", kind: .warning)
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
            problem("models", "\(applicationName) could not load the Codex model list: \(CodexClient.reason(error)).", kind: .warning)
        }
        updateStatus { state in
            if state.settings == nil || state.settingsSeeded {
                state.settings = WireThreadSettings(cwd: thread.cwd, model: thread.model, effort: thread.reasoningEffort)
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
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            if native {
                params["includeHidden"] = true
                if let provider { params["modelProvider"] = .string(provider) }
            }
            let page = try await client.request("model/list", .object(params)).decode(WirePage<WireModel>.self)
            models += page.data
            cursor = page.nextCursor
        } while cursor != nil
        return models
    }

    /// Pages turns newest first; each page yields a `.reset` with everything known so far. A failed page shows
    /// `problem:history` and is requested again with backoff.
    private func loadHistory(clearing: Bool) async {
        if clearing {
            state.withLock { state in
                for update in state.conversation.clear() { conversationSubscribers.yield(update) }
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
                problem("history", "\(applicationName) could not load the history of this Codex thread: \(reason). Retrying.")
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
                updateCommandDirectory(&state)
                updateIdleTime(&state)
            }
            updateActivity { $0.rootTurns(page.data); return [] }
            problem("history", nil)
            if cursor == nil {
                _ = await withRetries("listing background terminals of \(threadID)") { try await self.refreshTerminals() }
                return
            }
        }
    }
}
