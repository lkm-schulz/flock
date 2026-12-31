import AgentKit
import Foundation

/// Subagents of one Codex thread from its conversation items: multi-agent v2 `subAgentActivity` items and v1
/// `collabAgentToolCall` spawns (docs/research/codex.md#subagents-and-reviews). Pure.
///
/// Contract:
/// - `record` keeps what one item says about subagents, by item id; the item itself stays in the conversation.
/// - `apply(to:)` returns one `Subagent` per start, in item order, and the items with the state of each v2 subagent
///   applied to its starting tool.
/// - v2: a `started` item starts a subagent (`Subagent.id` and `entryID` = item id, `agentID` = thread); a later
///   `completed` item of its thread makes it completed, `interrupted` stopped; `interacted` changes nothing. A thread in
///   `active` runs whatever the items say (a follow-up task runs a completed subagent again). A running subagent whose
///   thread is in `ended` takes that state: neither `turn/interrupt` on the child thread nor a daemon that stopped
///   during its turn leaves a root item. `changedAt` is the index of the item of the latest change; the duration spans
///   the start and end items.
/// - v1: a `spawnAgent` call with a receiver thread starts a subagent; its state comes from the latest `agentsStates`
///   entry of that thread in any collab item, else from the call status. The starting tool keeps the Codex status.
/// - Agent type: the role of the thread, else its nickname (`threads`); description: the task name, the last component
///   of the agent path, or the prompt of a v1 spawn.
/// - The closing message of the latest ended turn of the subagent thread (`threadReports`) becomes the output of its
///   starting tool.
struct CodexSubagents: Sendable, Hashable {
    enum Event: Sendable, Hashable {
        case activity(WireSubagentActivity, at: Date?)
        /// v1 `agentsStates` of a collab item, by thread.
        case states([String: Subagent.State])
    }

    struct ThreadInfo: Sendable, Hashable {
        var nickname: String?
        var role: String?

        init(nickname: String? = nil, role: String? = nil) {
            self.nickname = nickname
            self.role = role
        }
    }

    private(set) var events: [String: Event] = [:]
    /// Threads of the v2 subagents started so far.
    private(set) var threadIDs: Set<String> = []
    /// Nickname and role of subagent threads, as `thread/read` reports them.
    var threads: [String: ThreadInfo] = [:]
    /// Subagent threads that run a turn now.
    var active: Set<String> = []
    /// How the latest turn of each subagent thread ended, by thread; none while a turn runs.
    var ended: [String: Subagent.State] = [:]
    /// Closing message of the latest ended turn of each subagent thread, by thread id.
    var threadReports: [String: String] = [:]

    mutating func record(_ event: Event, itemID: String) {
        events[itemID] = event
        if case let .activity(activity, _) = event, activity.kind == .started { threadIDs.insert(activity.threadID) }
    }

    mutating func record(_ item: WireItem) {
        let date = item.startedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        switch item.body {
        case let .subAgentActivity(activity):
            record(.activity(activity, at: date), itemID: item.id)
        case let .collabAgentToolCall(call) where !call.agentsStates.isEmpty:
            events[item.id] = .states(call.agentsStates.mapValues { Self.state($0.status) })
        default:
            break
        }
    }

    /// The item starts a v2 subagent; its tool status follows the subagent, not the turn.
    func startsSubagent(_ itemID: String) -> Bool {
        if case let .activity(activity, _)? = events[itemID] { activity.kind == .started } else { false }
    }

    func apply(to items: [ConversationItem]) -> (items: [ConversationItem], subagents: [Subagent]) {
        var agents: [Subagent] = []
        var byThread: [String: Int] = [:]
        var isV2: Set<Int> = []
        for (index, item) in items.enumerated() {
            switch events[item.id] {
            case let .activity(activity, date)?:
                switch activity.kind {
                case .started:
                    let position = agents.count
                    byThread[activity.threadID] = position
                    isV2.insert(position)
                    agents.append(Subagent(
                        id: item.id, entryID: item.id, agentID: activity.threadID, agentType: type(of: activity.threadID),
                        description: Self.taskName(activity.path), isBackground: true, state: .running, started: date,
                        changedAt: index
                    ))
                case .completed, .interrupted:
                    guard let position = byThread[activity.threadID] else { continue }
                    agents[position].state = activity.kind == .completed ? .completed : .stopped
                    agents[position].detail = activity.kind == .interrupted ? "Interrupted" : nil
                    if let start = agents[position].started, let date {
                        agents[position].durationMilliseconds = max(0, Int(date.timeIntervalSince(start) * 1000))
                    }
                    agents[position].changedAt = index
                case .interacted:
                    continue
                }
            case let .states(states)?:
                if let spawn = v1Spawn(item, index: index) {
                    byThread[spawn.agentID ?? ""] = agents.count
                    agents.append(spawn)
                }
                for (thread, state) in states {
                    guard let position = byThread[thread], !isV2.contains(position), agents[position].state != state else { continue }
                    agents[position].state = state
                    agents[position].changedAt = index
                }
            case nil:
                if let spawn = v1Spawn(item, index: index) {
                    byThread[spawn.agentID ?? ""] = agents.count
                    agents.append(spawn)
                }
            }
        }
        var patched = items
        let positions = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (position, agent) in agents.enumerated() {
            if let thread = agent.agentID, active.contains(thread), agent.state != .running {
                agents[position].state = .running
                agents[position].detail = nil
                agents[position].durationMilliseconds = nil
            } else if let thread = agent.agentID, isV2.contains(position), let end = ended[thread], agent.state == .running {
                agents[position].state = end
                agents[position].detail = end == .stopped ? "Interrupted" : nil
            }
            guard isV2.contains(position), let index = positions[agent.entryID] else { continue }
            let report = agent.agentID.flatMap { threadReports[$0] }
            patched[index] = Self.patch(items[index], with: agents[position], report: report)
        }
        return (patched, agents)
    }

    /// A v1 `spawnAgent` call with its receiver thread, running unless the call failed or stopped.
    private func v1Spawn(_ item: ConversationItem, index: Int) -> Subagent? {
        guard case let .tool(tool) = item.content, case let .subagent(call) = tool.kind, let thread = call.agentID else {
            return nil
        }
        let state: Subagent.State = switch tool.status {
        case .failed: .failed
        case .declined, .interrupted: .stopped
        case .running, .completed: .running
        }
        return Subagent(
            id: item.id, entryID: item.id, agentID: thread, agentType: type(of: thread),
            description: call.description ?? tool.summary, isBackground: true, state: state, started: item.timestamp,
            changedAt: index
        )
    }

    private func type(of thread: String) -> String? {
        threads[thread].flatMap { $0.role ?? $0.nickname }
    }

    private static func patch(_ item: ConversationItem, with agent: Subagent, report: String?) -> ConversationItem {
        guard case var .tool(tool) = item.content, case var .subagent(call) = tool.kind else { return item }
        call.agentType = agent.agentType
        tool.kind = .subagent(call)
        tool.status = switch agent.state {
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        case .stopped: .interrupted
        }
        if let report { tool.output = report }
        var result = item
        result.content = .tool(tool)
        return result
    }

    /// `worker_one` for `/root/worker_one`.
    static func taskName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// State a subagent has once its latest turn has `status` (`WireTurn.status`); nil while the turn runs.
    static func end(_ status: String) -> Subagent.State? {
        switch status {
        case "completed": .completed
        case "interrupted": .stopped
        case "failed": .failed
        default: nil
        }
    }

    /// v1 `CollabAgentStatus`.
    static func state(_ status: String) -> Subagent.State {
        switch status {
        case "pendingInit", "running": .running
        case "errored", "notFound": .failed
        case "interrupted", "shutdown": .stopped
        default: .completed
        }
    }
}
