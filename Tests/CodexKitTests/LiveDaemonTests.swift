import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

/// Opt-in check against a real Codex app-server daemon.
/// `CODEXKIT_LIVE_HOME` names a throwaway `CODEX_HOME` whose daemon runs on `scripts/fake-codex-provider.py`;
/// `CODEXKIT_LIVE_CWD` is a trusted working directory of that home.
/// Never point it at `~/.codex`: the test starts threads and changes their settings.
/// Threads start with `threadSource` `user`, as TUI threads do; the integration places only those in the daemon.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_HOME"] != nil))
struct LiveDaemonTests {
    private let home = URL(filePath: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_HOME"] ?? "/nonexistent")
    private let cwd = ProcessInfo.processInfo.environment["CODEXKIT_LIVE_CWD"] ?? FileManager.default.temporaryDirectory.path

    @Test func promptTurnSettingsAndHistory() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        let started = try await client.request("thread/start", ["cwd": .string(cwd), "threadSource": "user"])
        let threadID = try #require(started["thread"]?["id"]?.stringValue)
        let integration = CodexIntegration(codexHome: home, client: client, herdr: nil)
        // The session starts the tracking of loaded threads; its placement turns to the daemon once they are listed.
        let session = integration.session(AgentSessionID(kind: .codex, value: threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually(timeout: .seconds(10)) { integration.placement(of: threadID) == .daemon })

        var conversation = Conversation()
        var updates = session.conversation().makeAsyncIterator()
        try await session.send(PromptSubmission(text: "live hello", clientID: "live-1"))
        while let update = try await updates.next() {
            conversation.apply(update)
            if conversation.items.contains(where: { if case .turnEnded = $0.content { true } else { false } }) { break }
        }
        let prompt = conversation.items.compactMap { if case let .userPrompt(prompt) = $0.content { prompt } else { nil } }.first
        #expect(prompt?.clientID == "live-1")
        #expect(conversation.items.contains { if case let .assistantText(text) = $0.content { text.contains("live hello") } else { false } })

        // The collaboration setting exists once `thread/resume` succeeds; before the first turn is recorded, the status
        // comes from `thread/read`, which has none, and the resume retries.
        var status = session.status().makeAsyncIterator()
        while let next = await status.next(), !next.settings.contains(where: { $0.id == SettingsMapper.collaboration }) {}
        try await session.setSetting(SettingsMapper.collaboration, to: "plan")
        var mode: String?
        while let next = await status.next() {
            mode = next.settings.first { $0.id == SettingsMapper.collaboration }?.current
            if mode == "plan" { break }
        }
        #expect(mode == "plan")

        // A second core reads the finished turn back through `thread/turns/list` with full items.
        let reader = CodexThreadCore(threadID: threadID, client: client)
        var history = reader.conversation().makeAsyncIterator()
        while let update = try await history.next() {
            guard case let .reset(items, true) = update, !items.isEmpty else { continue }
            #expect(items.contains { if case let .assistantText(text) = $0.content { text.contains("live hello") } else { false } })
            break
        }
    }

    /// Needs a model catalog with `multi_agent_version` `v2` and the fake provider directive
    /// `tool: <namespace>.<name> <json>` (docs/research/codex.md Q12).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_MULTI_AGENT"] != nil))
    func subagentListsStreamsAndStops() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        let started = try await client.request("thread/start", ["cwd": .string(cwd), "threadSource": "user"])
        let threadID = try #require(started["thread"]?["id"]?.stringValue)
        let integration = CodexIntegration(codexHome: home, client: client, herdr: nil)
        let session = integration.session(AgentSessionID(kind: .codex, value: threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually(timeout: .seconds(10)) { integration.placement(of: threadID) == .daemon })
        #expect(session.capabilities.isSuperset(of: [.subagents, .interruptSubagent]))
        #expect(!session.capabilities.contains(.subagentMessages))

        var conversation = Conversation()
        var updates = session.conversation().makeAsyncIterator()
        func until(_ done: () -> Bool) async throws {
            while !done(), let update = try await updates.next() { conversation.apply(update) }
        }
        let spawn = #"tool: collaboration.spawn_agent {"task_name":"worker_one","message":"slow: 20","fork_turns":"none"}"#
        try await session.send(PromptSubmission(text: spawn, clientID: "live-spawn"))
        try await until { conversation.subagents.first?.agentType != nil }
        let subagent = try #require(conversation.subagents.first)
        #expect(subagent.description == "worker_one")
        #expect(subagent.state == .running)

        var child = Conversation()
        var childUpdates = session.subagentConversation(subagent).makeAsyncIterator()
        while let update = try await childUpdates.next() {
            child.apply(update)
            if child.items.contains(where: { if case let .assistantText(text) = $0.content { text.contains("chunk1") } else { false } }) {
                break
            }
        }
        try await session.interrupt(subagent: subagent)
        try await until { conversation.subagents.first?.isFinished == true }
        #expect(conversation.subagents.first?.state != .running)
    }

    @Test func rewindDropsTheTurnAndCompactionCompacts() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        let started = try await client.request("thread/start", ["cwd": .string(cwd), "threadSource": "user"])
        let threadID = try #require(started["thread"]?["id"]?.stringValue)
        let integration = CodexIntegration(codexHome: home, client: client, herdr: nil)
        // The session starts the tracking of loaded threads; its placement turns to the daemon once they are listed.
        let session = integration.session(AgentSessionID(kind: .codex, value: threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually(timeout: .seconds(10)) { integration.placement(of: threadID) == .daemon })
        #expect(session.capabilities.isSuperset(of: [.rewind, .compaction]))

        var conversation = Conversation()
        var updates = session.conversation().makeAsyncIterator()
        func turnEnds() -> Int { conversation.items.count { if case .turnEnded = $0.content { true } else { false } } }
        func prompts() -> [UserPrompt] {
            conversation.items.compactMap { if case let .userPrompt(prompt) = $0.content { prompt } else { nil } }
        }
        func until(_ done: () -> Bool) async throws {
            while !done(), let update = try await updates.next() { conversation.apply(update) }
        }
        try await session.send(PromptSubmission(text: "first", clientID: "live-first"))
        try await until { turnEnds() >= 1 }
        try await session.send(PromptSubmission(text: "second", clientID: "live-second"))
        try await until { turnEnds() >= 2 }
        let second = try #require(prompts().first { $0.text == "second" })
        let secondID = try #require(conversation.items.first { if case let .userPrompt(prompt) = $0.content { prompt == second } else { false } }?.id)

        try await session.rewind(beforePrompt: secondID)
        try await until { prompts().map(\.text) == ["first"] && turnEnds() == 1 }
        let turns = try await client.request("thread/turns/list", ["threadId": .string(threadID)])
        #expect(turns["data"]?.arrayValue?.count == 1)

        try await session.compact()
        try await until {
            conversation.compacting == nil && conversation.items.contains { if case .compaction = $0.content { true } else { false } }
        }
    }
}
