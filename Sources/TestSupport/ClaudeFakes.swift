import AgentKit
import ClaudeKit
import Foundation
import HerdrKit
import KeymapKit
import Synchronization

/// `TranscriptSource` serving `initial` lines as complete snapshot and lines appended with `append`.
/// Records passed without line become one line each without node.
public final class FakeTranscriptSource: TranscriptSource {
    private let state: Mutex<[TranscriptID: [TranscriptLine]]>
    private let updates = Broadcast<(TranscriptID, [TranscriptLine])>()

    public init(lines: [TranscriptID: [TranscriptLine]]) {
        state = Mutex(lines)
    }

    public convenience init(initial: [TranscriptID: [TranscriptRecord]] = [:]) {
        self.init(lines: initial.mapValues(Self.lines))
    }

    public func append(_ records: [TranscriptRecord], to id: TranscriptID) {
        append(lines: Self.lines(records), to: id)
    }

    public func append(lines: [TranscriptLine], to id: TranscriptID) {
        state.withLock { $0[id, default: []] += lines }
        updates.send((id, lines))
    }

    private static func lines(_ records: [TranscriptRecord]) -> [TranscriptLine] {
        records.map { TranscriptLine(records: [$0]) }
    }

    public func lines(_ id: TranscriptID) -> AsyncThrowingStream<TranscriptUpdate, Error> {
        // Register before reading the history so no append falls between both.
        let live = updates.stream()
        let history = state.withLock { $0[id] ?? [] }
        return AsyncThrowingStream { continuation in
            continuation.yield(.snapshot(history, complete: true))
            let task = Task {
                do {
                    for try await (target, lines) in live where target == id && !lines.isEmpty {
                        continuation.yield(.appended(lines))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `LiveStreamSource` delivering deltas passed to `send`.
public final class FakeLiveStreamSource: LiveStreamSource {
    private let updates = Broadcast<(ClaudeSessionID, [LiveDelta])>()

    public init() {}

    public func send(_ deltas: [LiveDelta], for session: ClaudeSessionID) { updates.send((session, deltas)) }

    public func deltas(for session: ClaudeSessionID) -> AsyncStream<[LiveDelta]> {
        filtered(updates.nonThrowingStream(), session)
    }
}

/// `SessionStartSource` yielding every batch passed to `send` to the streams open at that time.
public final class FakeSessionStartSource: SessionStartSource {
    private let updates = Broadcast<[SessionStartReport]>()

    public init() {}

    public func send(_ reports: [SessionStartReport]) {
        updates.send(reports)
    }

    public func reports() -> AsyncStream<[SessionStartReport]> {
        updates.nonThrowingStream()
    }
}

/// `CompactionSource` holding every event passed to `init` or `send`; each stream yields the history first.
public final class FakeCompactionSource: CompactionSource {
    private let history: Mutex<[ClaudeSessionID: [CompactionEvent]]>
    private let updates = Broadcast<(ClaudeSessionID, [CompactionEvent])>()

    public init(initial: [ClaudeSessionID: [CompactionEvent]] = [:]) {
        history = Mutex(initial)
    }

    public func send(_ events: [CompactionEvent], for session: ClaudeSessionID) {
        history.withLock { $0[session, default: []] += events }
        updates.send((session, events))
    }

    public func events(for session: ClaudeSessionID) -> AsyncStream<[CompactionEvent]> {
        let live = filtered(updates.nonThrowingStream(), session)
        let recorded = history.withLock { $0[session] ?? [] }
        return AsyncStream { continuation in
            if !recorded.isEmpty { continuation.yield(recorded) }
            let task = Task {
                for await value in live { continuation.yield(value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `HookBridge` holding requests in memory; `respond` records the decision and removes the request.
/// `setProblem` sets the value `problems()` reports.
public final class FakeHookBridge: HookBridge {
    private let state: Mutex<(pending: [HookRequest], responses: [String: HookDecision])>
    private let updates = Broadcast<[HookRequest]>()
    private let problem = Mutex<ClaudeError?>(nil)
    private let problemUpdates = Broadcast<ClaudeError?>()

    public init(pending: [HookRequest] = []) {
        state = Mutex((pending.sorted { $0.created < $1.created }, [:]))
    }

    public var responses: [String: HookDecision] { state.withLock { $0.responses } }

    public func add(_ request: HookRequest) {
        updates.send(state.withLock { state in
            state.pending.append(request)
            state.pending.sort { $0.created < $1.created }
            return state.pending
        })
    }

    public func requests() -> AsyncStream<[HookRequest]> {
        // Initial value read under the same lock order as `add`; a concurrent add may repeat the list once.
        let stream = updates.nonThrowingStream()
        let current = state.withLock { $0.pending }
        return AsyncStream { continuation in
            continuation.yield(current)
            let task = Task {
                for await value in stream { continuation.yield(value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func respond(to request: HookRequest, with decision: HookDecision) async throws {
        _ = try decision.hookOutput(for: request.kind)
        let remaining = try state.withLock { state in
            guard let index = state.pending.firstIndex(where: { $0.id == request.id }) else {
                throw ClaudeError.requestGone(id: request.id)
            }
            state.pending.remove(at: index)
            state.responses[request.id] = decision
            return state.pending
        }
        updates.send(remaining)
    }

    /// Withdraws a request, as when its hook exits after a terminal answer.
    public func withdraw(_ id: String) {
        updates.send(state.withLock { state in
            state.pending.removeAll { $0.id == id }
            return state.pending
        })
    }

    public func setProblem(_ value: ClaudeError?) {
        problem.withLock { $0 = value }
        problemUpdates.send(value)
    }

    public func problems() -> AsyncStream<ClaudeError?> {
        let stream = problemUpdates.nonThrowingStream()
        let current = problem.withLock { $0 }
        return AsyncStream { continuation in
            continuation.yield(current)
            let task = Task {
                for await value in stream { continuation.yield(value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `AgentController` recording every call.
public final class FakeAgentController: AgentController {
    public enum Call: Sendable, Hashable {
        case prompt(String, AgentTarget)
        case interrupt(AgentTarget)
        case setModel(String, AgentTarget)
        case setEffort(Effort, AgentTarget)
        case setPermissionMode(PermissionMode, AgentTarget)
        case cyclePermissionMode([PaneKey], AgentTarget)
        case run(SlashCommand, AgentTarget)
        case discardQueuedPrompts(lines: Int, AgentTarget)
        case promptSubagent(String, files: [String], subagent: String, AgentTarget)
        case clearInput(PromptInputBox, AgentTarget)
    }

    private let state = Mutex<[Call]>([])
    private let inputs = Mutex<[PaneID: PromptInputBox]>([:])

    public init() {}

    /// Sets the prompt input `input(of:)` reports for `pane`; `clearInput` empties it.
    public func setInput(_ box: PromptInputBox?, of pane: PaneID) { inputs.withLock { $0[pane] = box } }

    public var calls: [Call] { state.withLock { $0 } }

    private func record(_ call: Call) { state.withLock { $0.append(call) } }

    public func prompt(_ text: String, to target: AgentTarget) async throws { record(.prompt(text, target)) }
    public func interrupt(_ target: AgentTarget) async throws { record(.interrupt(target)) }
    public func setModel(_ model: String, for target: AgentTarget) async throws { record(.setModel(model, target)) }
    public func setEffort(_ effort: Effort, for target: AgentTarget) async throws { record(.setEffort(effort, target)) }
    public func setPermissionMode(_ mode: PermissionMode, for target: AgentTarget) async throws {
        record(.setPermissionMode(mode, target))
    }
    public func cyclePermissionMode(pressing keys: [PaneKey], for target: AgentTarget) async throws -> PermissionMode? {
        record(.cyclePermissionMode(keys, target))
        return nil
    }
    public func run(_ command: SlashCommand, on target: AgentTarget) async throws { record(.run(command, target)) }
    public func discardQueuedPrompts(lines: Int, of target: AgentTarget) async throws {
        record(.discardQueuedPrompts(lines: lines, target))
    }

    public func prompt(_ text: String, pasting files: [String], toSubagent subagent: Subagent, on target: AgentTarget) async throws {
        record(.promptSubagent(text, files: files, subagent: subagent.id, target))
    }
    public func input(of target: AgentTarget) async throws -> PromptInputBox? { inputs.withLock { $0[target.pane] } }
    public func clearInput(_ box: PromptInputBox, of target: AgentTarget) async throws {
        record(.clearInput(box, target))
        inputs.withLock { $0[target.pane] = PromptInputBox(rows: []) }
    }
}

/// `StatusSource` serving the latest status set with `send`.
public final class FakeStatusSource: StatusSource {
    private let state: Mutex<[ClaudeSessionID: StatusSnapshot]>
    private let updates = Broadcast<(ClaudeSessionID, StatusSnapshot)>()

    public init(initial: [ClaudeSessionID: StatusSnapshot] = [:]) {
        state = Mutex(initial)
    }

    public func send(_ status: StatusSnapshot, for session: ClaudeSessionID) {
        state.withLock { $0[session] = status }
        updates.send((session, status))
    }

    public func status(for session: ClaudeSessionID) -> AsyncStream<StatusSnapshot> {
        let live = filtered(updates.nonThrowingStream(), session)
        let current = state.withLock { $0[session] }
        return AsyncStream { continuation in
            if let current { continuation.yield(current) }
            let task = Task {
                for await value in live { continuation.yield(value) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `SubagentActivitySource` serving the activity set with `send`, keyed by `toolUseID`, and the transcripts given at
/// init; a subagent without activity stays silent.
public final class FakeSubagentActivitySource: SubagentActivitySource {
    private let state: Mutex<[String: SubagentActivity]>
    private let updates = Broadcast<(String, SubagentActivity)>()
    /// Subagent transcripts under `TranscriptID(session:subagent:)` with the `toolUseID` as subagent.
    private let transcripts: FakeTranscriptSource

    public init(initial: [String: SubagentActivity] = [:], transcripts: [TranscriptID: [TranscriptRecord]] = [:]) {
        state = Mutex(initial)
        self.transcripts = FakeTranscriptSource(initial: transcripts)
    }

    public func transcript(of subagent: SubagentReference) -> AsyncThrowingStream<TranscriptUpdate, Error> {
        transcripts.lines(TranscriptID(session: subagent.session, subagent: subagent.toolUseID))
    }

    public func send(_ activity: SubagentActivity, toolUseID: String) {
        state.withLock { $0[toolUseID] = activity }
        updates.send((toolUseID, activity))
    }

    public func activity(of subagent: SubagentReference) -> AsyncThrowingStream<SubagentActivity, Error> {
        let live = updates.stream()
        let current = state.withLock { $0[subagent.toolUseID] }
        return AsyncThrowingStream { continuation in
            if let current { continuation.yield(current) }
            let task = Task {
                do {
                    for try await (id, activity) in live where id == subagent.toolUseID { continuation.yield(activity) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `SlashCommandCatalog` returning `commands` for every project.
public struct FakeSlashCommandCatalog: SlashCommandCatalog {
    public var commands: [SlashCommandInfo]

    public init(commands: [SlashCommandInfo] = FileSlashCommandCatalog.builtIns) {
        self.commands = commands
    }

    public func commands(projectDirectory: URL?) async -> [SlashCommandInfo] { commands }
}

private func filtered<Value: Sendable>(
    _ stream: AsyncStream<(ClaudeSessionID, Value)>, _ session: ClaudeSessionID
) -> AsyncStream<Value> {
    AsyncStream { continuation in
        let task = Task {
            for await (target, value) in stream where target == session { continuation.yield(value) }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

extension ClaudeIntegration {
    /// A `ClaudeIntegration` on fakes; Herdr agent status comes from `store`, as in the app.
    @MainActor public static func fake(
        store: any HerdrSessionStore,
        transcripts: any TranscriptSource = FakeTranscriptSource(initial: [:]),
        liveStreams: any LiveStreamSource = FakeLiveStreamSource(),
        compactions: any CompactionSource = FakeCompactionSource(),
        status: any StatusSource = FakeStatusSource(),
        hooks: any HookBridge = FakeHookBridge(pending: []),
        controller: any AgentController = FakeAgentController(),
        input: any PaneInput = FakeHerdrCommands(),
        screens: any PaneScreenReader = FakePaneScreenReader(),
        slashCommands: any SlashCommandCatalog = FakeSlashCommandCatalog(),
        subagents: any SubagentActivitySource = FakeSubagentActivitySource(),
        sessionStarts: any SessionStartSource = FakeSessionStartSource(),
        keymaps: (any ClaudeKeymapSource)? = FakeClaudeKeymapSource(),
        chatKeySettings: ClaudeChatKeySettings? = nil,
        attachedBackgroundSessions: AttachedBackgroundSessionFollower? = nil
    ) -> ClaudeIntegration {
        ClaudeIntegration(
            sources: ClaudeSessionSources(
                transcripts: transcripts, liveStreams: liveStreams, compactions: compactions, status: status,
                agentWorking: { id in
                    await MainActor.run { store.snapshot.agents.first { $0.claudeSession == id }?.status == .working }
                }
            ),
            hooks: hooks, controller: controller, input: input, screens: screens, slashCommands: slashCommands,
            subagents: subagents, sessionStarts: sessionStarts, keymaps: keymaps, chatKeySettings: chatKeySettings,
            attachedBackgroundSessions: attachedBackgroundSessions,
            agentStatus: { pane in await MainActor.run { store.snapshot.agent(in: pane)?.status ?? .unknown } }
        )
    }
}
