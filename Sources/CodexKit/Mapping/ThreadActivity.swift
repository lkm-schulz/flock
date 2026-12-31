import AgentKit
import Foundation
import HerdrKit

/// Phase of the main agent of one root thread, from thread statuses and turns of the root thread and its subagent
/// threads. Pure; the caller performs the lookups it asks for.
///
/// Contract (rule from `docs/research/codex.md#subagents-and-reviews`):
/// - `phase` is nil until the status of the root thread is known (`rootStatus(_:)` or a status notification).
/// - `working` while the root thread status is `active` (also while it waits on an approval or a question) or a turn
///   of the root thread is in progress. Any other root status (`idle`, `systemError`, `notLoaded`) ends the running
///   root turns: a lost `turn/completed` must not keep the root working.
/// - Otherwise `waitingForBackgroundAgents(n)` while n > 0 subagent threads work: a descendant thread with status
///   `active`, or any thread with an `inProgress` turn whose `rootTurnId` is a turn of the root thread.
/// - `idle` otherwise.
/// - `awaitsUser` while the root thread or a descendant thread is `active` with the flag `waitingOnApproval` or
///   `waitingOnUserInput` (an approval or a sync question; an async question sets no flag), whatever the phase.
/// - Descendants: threads whose `parentThreadId` is the root thread or a descendant. A thread with a turn for a root
///   turn is one too. `handle(method:params:)` and `loaded(_:)` return lookups for unknown threads (a thread is looked
///   up once, while active or loaded): `.parent` asks for its `parentThreadId` (`parent(_:of:)`, or
///   `lookupFailed(_:)` to look it up again later), `.status` for the status of a thread found to be a descendant
///   without a notified status (`readStatus(_:_:)`). A thread whose parent is not classified yet waits for it, and
///   the parent is looked up when unknown; a thread without parent belongs elsewhere. A status notified after the
///   lookup was requested wins over the status read.
/// - `turn/completed` ends the turn and the turns of the same thread started for it (`rootTurnId`): a review
///   (`review/start`) runs an inner turn that never completes on its own.
/// - `notLoaded` and `thread/closed` end the threads and turns of that thread.
/// - `handle(method:params:)` throws the decoding error of a notification it cannot read and changes nothing.
/// - `reset()` forgets everything except threads known to belong elsewhere (a reconnect attaches again).
struct ThreadActivity {
    /// A lookup the caller performs for the activity.
    enum Lookup: Hashable, Sendable {
        /// `parentThreadId` of the thread, for `parent(_:of:)`.
        case parent(String)
        /// Current status of a descendant thread (`thread/read`), for `readStatus(_:_:)`.
        case status(String)
    }

    let rootThreadID: String
    private var rootStatus: WireThreadStatus?
    private var rootTurns: Set<String> = []
    /// Turns in progress that count: turn id to thread id.
    private var runningTurns: [String: String] = [:]
    /// Running turns started for another turn of the same thread: turn id to that root turn id.
    private var innerTurns: [String: String] = [:]
    /// Descendant threads with their latest status (nil while unknown).
    private var descendants: [String: WireThreadStatus?] = [:]
    /// Threads found to belong to another root thread.
    private var foreign: Set<String> = []
    /// Threads being classified, with the status notified since the lookup was requested.
    private var reading: [String: WireThreadStatus?] = [:]
    /// Threads being classified that wait for the classification of their parent: parent to children.
    private var waiting: [String: Set<String>] = [:]

    /// Notifications `handle(method:params:)` uses, of any thread.
    static let methods: Set<String> = ["thread/status/changed", "thread/closed", "turn/started", "turn/completed"]

    init(rootThreadID: String) {
        self.rootThreadID = rootThreadID
    }

    var phase: AgentPhase? {
        guard let rootStatus else { return nil }
        if rootStatus.type == "active" || runningTurns.values.contains(rootThreadID) { return .working }
        let agents = workingSubagents
        return agents.isEmpty ? .idle : .waitingForBackgroundAgents(agents.count)
    }

    /// Subagent threads that work now: the threads `waitingForBackgroundAgents` counts, whatever the root does.
    var workingSubagents: Set<String> {
        var agents = Set(runningTurns.values.filter { $0 != rootThreadID })
        for case let (thread, status?) in descendants where status.type == "active" { agents.insert(thread) }
        return agents
    }

    /// The root thread or a descendant waits for an approval or a sync question (contract).
    var awaitsUser: Bool {
        Self.waits(rootStatus) || descendants.values.contains { Self.waits($0) }
    }

    private static func waits(_ status: WireThreadStatus?) -> Bool {
        guard let status, status.type == "active" else { return false }
        return status.activeFlags?.contains { $0 == "waitingOnApproval" || $0 == "waitingOnUserInput" } == true
    }

    mutating func reset() {
        self = ThreadActivity(rootThreadID: rootThreadID, foreign: foreign)
    }

    private init(rootThreadID: String, foreign: Set<String>) {
        self.rootThreadID = rootThreadID
        self.foreign = foreign
    }

    /// Status of the root thread from `thread/resume` or `thread/read`; a missing status counts as idle.
    mutating func rootStatus(_ status: WireThreadStatus?) {
        rootStatus = status ?? WireThreadStatus(type: "idle")
    }

    /// Turns of the root thread from history; only their ids count, the root status tells whether one runs.
    mutating func rootTurns(_ turns: [WireTurn]) {
        rootTurns.formUnion(turns.map(\.id))
    }

    /// Loaded threads of the daemon; returns the lookups of the unknown ones.
    mutating func loaded(_ threadIDs: Set<String>) -> [Lookup] {
        threadIDs.sorted().filter { startReading($0) }.map(Lookup.parent)
    }

    /// Applies one notification of any thread; returns the lookups to perform.
    mutating func handle(method: String, params: JSONValue) throws -> [Lookup] {
        switch method {
        case "thread/status/changed":
            let event = try params.decode(WireThreadStatusEvent.self)
            return status(event.status, of: event.threadId)
        case "thread/closed":
            guard let thread = params["threadId"]?.stringValue else { throw AgentError.invalidResponse("no threadId") }
            return status(WireThreadStatus(type: "notLoaded"), of: thread)
        case "turn/started":
            let event = try params.decode(WireTurnEvent.self)
            let thread = event.threadId, turn = event.turn
            var lookups: [Lookup] = []
            if thread == rootThreadID {
                rootTurns.insert(turn.id)
            } else if let root = turn.rootTurnId, rootTurns.contains(root) {
                if !isDescendant(thread) {
                    let notified = reading.removeValue(forKey: thread) ?? nil
                    descendants[thread] = .some(notified)
                    lookups = settle(thread)
                }
            } else if !isDescendant(thread) {
                return []
            }
            if turn.status == "inProgress" {
                runningTurns[turn.id] = thread
                if thread == rootThreadID, let root = turn.rootTurnId, root != turn.id { innerTurns[turn.id] = root }
            }
            return lookups
        case "turn/completed":
            let event = try params.decode(WireTurnEvent.self)
            end(turn: event.turn.id)
            return []
        default:
            return []
        }
    }

    /// Classifies `threadID` by its `parentThreadId` (nil for a thread without parent); returns further lookups.
    mutating func parent(_ parent: String?, of threadID: String) -> [Lookup] {
        guard isReading(threadID) else { return [] }
        guard let parent, !foreign.contains(parent) else {
            reading[threadID] = nil
            foreign.insert(threadID)
            return settle(threadID)
        }
        if parent == rootThreadID || isDescendant(parent) {
            let notified = reading.removeValue(forKey: threadID) ?? nil
            descendants[threadID] = .some(notified)
            return (notified == nil ? [.status(threadID)] : []) + settle(threadID)
        }
        waiting[parent, default: []].insert(threadID)
        return startReading(parent) ? [.parent(parent)] : []
    }

    /// The lookup of the parent of `threadID` failed: it and the threads waiting for it are looked up again later.
    mutating func lookupFailed(_ threadID: String) {
        reading[threadID] = nil
        for child in waiting.removeValue(forKey: threadID) ?? [] { lookupFailed(child) }
    }

    /// Status of a descendant thread from `thread/read`; nil when the read failed. A notified status wins.
    mutating func readStatus(_ threadID: String, _ status: WireThreadStatus?) {
        guard let status, case .some(nil) = descendants[threadID] else { return }
        descendants[threadID] = .some(status)
    }

    private func isDescendant(_ thread: String) -> Bool { descendants.index(forKey: thread) != nil }
    private func isReading(_ thread: String) -> Bool { reading.index(forKey: thread) != nil }

    /// Classifies the threads waiting for `thread`, now classified.
    private mutating func settle(_ thread: String) -> [Lookup] {
        (waiting.removeValue(forKey: thread) ?? []).sorted().flatMap { parent(thread, of: $0) }
    }

    private mutating func end(turn: String) {
        runningTurns[turn] = nil
        innerTurns[turn] = nil
        for (inner, root) in innerTurns where root == turn {
            runningTurns[inner] = nil
            innerTurns[inner] = nil
        }
    }

    mutating func reconcileIdle() {
        _ = status(WireThreadStatus(type: "idle"), of: rootThreadID)
    }

    private mutating func status(_ status: WireThreadStatus, of thread: String) -> [Lookup] {
        if thread == rootThreadID {
            rootStatus = status
            if status.type != "active" {
                for (turn, owner) in runningTurns where owner == rootThreadID { end(turn: turn) }
            }
            return []
        }
        if isDescendant(thread) {
            if status.type == "notLoaded" {
                descendants.removeValue(forKey: thread)
                runningTurns = runningTurns.filter { $0.value != thread }
            } else {
                descendants[thread] = .some(status)
            }
            return []
        }
        if isReading(thread) {
            reading[thread] = .some(status)
            return []
        }
        guard status.type == "active", startReading(thread) else { return [] }
        reading[thread] = .some(status)
        return [.parent(thread)]
    }

    private mutating func startReading(_ thread: String) -> Bool {
        guard thread != rootThreadID, !isDescendant(thread), !foreign.contains(thread), !isReading(thread) else {
            return false
        }
        reading[thread] = .some(nil)
        return true
    }
}
