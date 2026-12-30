import AgentKit
import CodexKit
@testable import FlockKit
import Foundation
import TestSupport

/// A `FakeAgentSession` that a `CodexRuntime` over `client` feeds, as the Flock service feeds the chat of a thread.
/// Follows the thread until `stop()`; controls of the session reach no thread.
@MainActor
final class CodexFeed {
    let session: FakeAgentSession
    private let client: CodexClient
    private var task: Task<Void, Never>?

    init(thread: String, client: CodexClient) {
        let session = FakeAgentSession(
            id: AgentSessionID(kind: .codex, value: thread), pane: SampleChat.pane, capabilities: Provider.codex.capabilities
        )
        session.send(.reset([], isComplete: false))
        self.session = session
        self.client = client
        let runtime = CodexRuntime(client: client)
        task = Task {
            do {
                try await runtime.start(directory: "/", resume: thread) { event in
                    switch event {
                    case let .conversation(update): session.send(update)
                    case let .details(status): session.setStatus(status)
                    case let .cards(requests): session.setRequests(requests)
                    case let .failure(reason): print("codex-feed: \(reason)")
                    default: break
                    }
                }
                session.setSlashCommands(try await runtime.perform(.commands).commands ?? [])
                // The service polls the subagents a chat shows.
                while !Task.isCancelled {
                    for subagent in session.current.subagents {
                        let update = try await runtime.perform(.subagent(subagent))
                        session.setSubagent(subagent.id, items: update.items, progress: update.progress)
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
            } catch {
                print("codex-feed: \(error.localizedDescription)")
            }
            await runtime.stop()
        }
    }

    func stop() {
        task?.cancel()
        client.stop()
    }
}
