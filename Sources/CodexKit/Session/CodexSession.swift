import AgentKit
import Foundation
import HerdrKit

/// `AgentSession` over a thread loaded in the Codex app-server.
///
/// Contract: sessions of the same thread share one `CodexThreadCore` (one resume, one history load); the core lives as
/// long as a session or one of its streams does. Prompts start a turn, or queue behind the running one; `sendNow` steers
/// the queue and the prompt into the running turn.
struct CodexSession: AgentSession {
    let core: CodexThreadCore
    let pane: PaneID

    var id: AgentSessionID { core.sessionID }
    static let liveCapabilities = CodexThreadCore.liveCapabilities

    var capabilities: AgentCapabilities { Self.liveCapabilities }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> { retaining(core.conversation()) }
    func status() -> AsyncStream<SessionStatus> { retaining(core.status()) }
    func requests() -> AsyncStream<[AgentRequest]> { retaining(core.requests()) }

    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        try await core.respond(to: request, with: response)
    }

    func send(_ prompt: PromptSubmission) async throws { try await core.send(prompt) }
    func interrupt() async throws { try await core.interrupt() }
    func discardQueuedPrompts(_ prompts: [String]) async throws { try await core.discardQueuedPrompts() }
    func sendNow(_ prompt: PromptSubmission?) async throws { try await core.sendNow(prompt) }
    func setSetting(_ setting: AgentSettingID, to value: String) async throws { try await core.setSetting(setting, to: value) }
    func rewind(beforePrompt promptID: String) async throws { try await core.rewind(beforePrompt: promptID) }
    func compact() async throws { try await core.compact() }
    func stopBackgroundShell(_ id: BackgroundShell.ID) async throws { try await core.stopBackgroundShell(id) }
    func stopBackgroundShells() async throws { try await core.stopBackgroundShells() }

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        retaining(core.subagentConversation(subagent))
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        retaining(core.subagentProgress(subagent))
    }

    func interrupt(subagent: Subagent) async throws { try await core.interrupt(subagent: subagent) }

    /// The stream keeps the core alive while consumed, even after the session value is gone.
    private func retaining<Element: Sendable>(_ stream: AsyncThrowingStream<Element, Error>) -> AsyncThrowingStream<Element, Error> {
        let core = core
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in stream { continuation.yield(element) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                withExtendedLifetime(core) {}
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func retaining<Element: Sendable>(_ stream: AsyncStream<Element>) -> AsyncStream<Element> {
        let core = core
        return AsyncStream { continuation in
            let task = Task {
                for await element in stream { continuation.yield(element) }
                continuation.finish()
                withExtendedLifetime(core) {}
            }
            continuation.onTermination = { _ in task.cancel() }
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
