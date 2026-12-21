import AgentKit
import Foundation
import Synchronization

/// Parents of daemon threads (`parentThreadId` from `thread/read`), shared by the thread cores of one daemon
/// connection: every core classifies every loaded thread, and without sharing N Codex panes read about N² threads.
///
/// Contract:
/// - `parent(of:)` returns the parent thread id, nil for a thread without parent (a user thread).
/// - A thread is read once for all callers: concurrent calls share one `thread/read`, and a result stays known for the
///   life of the lineage, since the parent of a thread never changes.
/// - A failed read throws its error to every caller sharing it and is not remembered: the next call reads again.
/// - `record(_:of:)` stores a parent read elsewhere (the loaded-thread listing); a known parent stays.
final class CodexThreadLineage: Sendable {
    private let client: CodexClient
    private let reads = Mutex<[String: Task<String?, Error>]>([:])

    init(client: CodexClient) {
        self.client = client
    }

    func record(_ parent: String?, of thread: String) {
        reads.withLock { reads in
            if reads[thread] == nil { reads[thread] = Task<String?, Error> { parent } }
        }
    }

    func parent(of thread: String) async throws -> String? {
        let task = reads.withLock { reads in
            if let task = reads[thread] { return task }
            let client = client
            let task = Task<String?, Error> {
                guard let read = try await client.request("thread/read", ["threadId": .string(thread)])["thread"] else {
                    throw AgentError.invalidResponse("thread/read returned no thread")
                }
                return try read.decode(WireThread.self).parentThreadId
            }
            reads[thread] = task
            return task
        }
        do {
            return try await task.value
        } catch {
            reads.withLock { reads in
                if reads[thread] == task { reads[thread] = nil }
            }
            throw error
        }
    }
}
