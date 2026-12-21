import AgentKit
import Foundation
import HerdrKit

/// Activity (`ThreadActivity`) of every root thread the daemon holds, from notifications every client receives without
/// subscribing (`thread/status/changed`, `thread/closed`, `thread/started`) plus the turn notifications of threads
/// some core of the connection subscribed. Feeds the sidebar of panes whose chat is not open. Pure; the caller performs
/// the lookups it asks for.
///
/// Contract:
/// - Root threads: loaded user threads without `parentThreadId`, from `listed(_:loaded:)` and `thread/started`. A root
///   leaves at `thread/closed` or a `notLoaded` status; `reset()` forgets every root (disconnect).
/// - Each root follows the `ThreadActivity` rule; `activities` holds the phase of every root whose status is known and
///   `awaitsUser` from the same activity.
/// - Lookups are deduplicated across roots, and every result goes to every root (a root ignores a thread it does not
///   classify).
/// - `handle(method:params:)` throws the decoding error of a notification it cannot read; roots that read it before
///   the failure keep the change.
struct RootActivities {
    private var roots: [String: ThreadActivity] = [:]

    var activities: [String: SessionActivity] {
        roots.compactMapValues { activity in
            activity.phase.map { SessionActivity(phase: $0, awaitsUser: activity.awaitsUser) }
        }
    }

    /// Notifications `handle(method:params:)` uses.
    static let methods = ThreadActivity.methods.union(["thread/started"])

    mutating func reset() {
        roots = [:]
    }

    /// The listing of the loaded threads after a connect: `threads` are the user threads described, `loaded` every
    /// loaded thread id. Replaces the roots; returns the lookups to perform.
    mutating func listed(_ threads: [WireThread], loaded: Set<String>) -> Set<ThreadActivity.Lookup> {
        roots = [:]
        var lookups: Set<ThreadActivity.Lookup> = []
        for thread in threads where Self.isRoot(thread) {
            lookups.formUnion(add(thread, loaded: loaded))
        }
        return lookups
    }

    mutating func handle(method: String, params: JSONValue) throws -> Set<ThreadActivity.Lookup> {
        if method == "thread/started" {
            let thread = try params.decode(WireThreadEvent.self).thread
            guard Self.isRoot(thread), roots[thread.id] == nil else { return [] }
            return add(thread, loaded: [])
        }
        if let thread = params["threadId"]?.stringValue, roots[thread] != nil, Self.ends(method, params) {
            roots[thread] = nil
            return []
        }
        var lookups: Set<ThreadActivity.Lookup> = []
        for id in roots.keys.sorted() {
            lookups.formUnion(try roots[id]!.handle(method: method, params: params))
        }
        return lookups
    }

    mutating func parent(_ parent: String?, of threadID: String) -> Set<ThreadActivity.Lookup> {
        var lookups: Set<ThreadActivity.Lookup> = []
        for id in roots.keys.sorted() { lookups.formUnion(roots[id]!.parent(parent, of: threadID)) }
        return lookups
    }

    mutating func lookupFailed(_ threadID: String) {
        for id in roots.keys { roots[id]!.lookupFailed(threadID) }
    }

    mutating func readStatus(_ threadID: String, _ status: WireThreadStatus?) {
        for id in roots.keys { roots[id]!.readStatus(threadID, status) }
    }

    private mutating func add(_ thread: WireThread, loaded: Set<String>) -> Set<ThreadActivity.Lookup> {
        var activity = ThreadActivity(rootThreadID: thread.id)
        activity.rootStatus(thread.status)
        let lookups = activity.loaded(loaded)
        roots[thread.id] = activity
        return Set(lookups)
    }

    private static func isRoot(_ thread: WireThread) -> Bool {
        thread.isUserThread && thread.parentThreadId == nil && thread.status?.type != "notLoaded"
    }

    /// The notification unloads its thread.
    private static func ends(_ method: String, _ params: JSONValue) -> Bool {
        method == "thread/closed" || (method == "thread/status/changed" && params["status"]?["type"]?.stringValue == "notLoaded")
    }
}
