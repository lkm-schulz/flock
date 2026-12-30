import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Synchronization
import Testing

/// Opt-in check against a real Codex app-server daemon.
/// `CODEXKIT_LIVE_HOME` names a throwaway `CODEX_HOME` whose daemon runs on `scripts/fake-codex-provider.py`;
/// `CODEXKIT_LIVE_CWD` is a trusted working directory of that home.
/// Never point it at `~/.codex`: the test starts threads and changes their settings.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_HOME"] != nil))
struct LiveDaemonTests {
    private let home = URL(filePath: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_HOME"] ?? "/nonexistent")
    private let cwd = ProcessInfo.processInfo.environment["CODEXKIT_LIVE_CWD"] ?? FileManager.default.temporaryDirectory.path

    @Test func promptTurnSettingsAndHistory() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let core = try await client.nativeThread(directory: cwd, resume: nil)

        var conversation = Conversation()
        var updates = core.conversation().makeAsyncIterator()
        try await core.send(PromptSubmission(text: "live hello", clientID: "live-1"))
        while let update = try await updates.next() {
            conversation.apply(update)
            if conversation.items.contains(where: { if case .turnEnded = $0.content { true } else { false } }) { break }
        }
        let prompt = conversation.items.compactMap { if case let .userPrompt(prompt) = $0.content { prompt } else { nil } }.first
        #expect(prompt?.clientID == "live-1")
        #expect(conversation.items.contains { if case let .assistantText(text) = $0.content { text.contains("live hello") } else { false } })

        // The status may show before the collaboration setting is known.
        var status = core.status().makeAsyncIterator()
        while let next = await status.next(), !next.settings.contains(where: { $0.id == SettingsMapper.collaboration }) {}
        try await core.setSetting(SettingsMapper.collaboration, to: "plan")
        var mode: String?
        while let next = await status.next() {
            mode = next.settings.first { $0.id == SettingsMapper.collaboration }?.current
            if mode == "plan" { break }
        }
        #expect(mode == "plan")

        // A second core reads the finished turn back through `thread/turns/list` with full items.
        let reader = CodexThreadCore(threadID: core.threadID, client: client)
        var history = reader.conversation().makeAsyncIterator()
        while let update = try await history.next() {
            guard case let .reset(items, true) = update, !items.isEmpty else { continue }
            #expect(items.contains { if case let .assistantText(text) = $0.content { text.contains("live hello") } else { false } })
            break
        }
    }

    /// Prepends a compaction threshold to the `config.toml` of the throwaway home and removes it afterwards.
    @Test func unloadAppliesTheThresholdAndKeepsTheSettings() async throws {
        let config = home.appending(path: "config.toml")
        let original = try String(contentsOf: config, encoding: .utf8)
        defer { try? original.write(to: config, atomically: true, encoding: .utf8) }
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let loads = Mutex(0)
        func turn(_ core: CodexThreadCore, _ text: String) async throws -> Bool {
            var conversation = Conversation()
            var updates = core.conversation().makeAsyncIterator()
            var compacts = false
            var sent = false
            while let update = try await updates.next() {
                conversation.apply(update)
                if conversation.compacting != nil { compacts = true }
                if !sent, case .reset(_, true) = update {
                    sent = true
                    try await core.send(PromptSubmission(text: text, clientID: text))
                }
                if sent, let prompt = conversation.items.lastIndex(where: {
                    if case let .userPrompt(prompt) = $0.content { prompt.clientID == text } else { false }
                }), conversation.items[prompt...].contains(where: { if case .turnEnded = $0.content { true } else { false } }) {
                    break
                }
            }
            return compacts
        }
        let first = try await client.nativeThread(directory: cwd, resume: nil) { loads.withLock { $0 += 1 } }
        #expect(try await !turn(first, "before"))
        #expect(loads.withLock { $0 } == 1)
        try await first.setSetting(SettingsMapper.collaboration, to: "plan")

        try ("model_auto_compact_token_limit = 10\n" + original).write(to: config, atomically: true, encoding: .utf8)
        let attached = try await client.nativeThread(directory: cwd, resume: first.threadID) { loads.withLock { $0 += 1 } }
        #expect(try await !turn(attached, "still loaded"))
        #expect(loads.withLock { $0 } == 1)

        try await attached.unload()
        let reloaded = try await client.nativeThread(directory: cwd, resume: first.threadID) { loads.withLock { $0 += 1 } }
        #expect(try await turn(reloaded, "reloaded"))
        #expect(loads.withLock { $0 } == 2)
        var status = reloaded.status().makeAsyncIterator()
        while let next = await status.next() {
            guard let mode = next.settings.first(where: { $0.id == SettingsMapper.collaboration })?.current else { continue }
            #expect(mode == "plan")
            break
        }
    }

    /// Needs the fake provider with `--review timeout`, `approvals_reviewer = "auto_review"`, and a short
    /// `[auto_review] timeout_ms`. The fake agent retries the command after the timeout.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_REVIEW"] == "timeout"))
    func timedOutAutoReviewReachesTheUser() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let core = try await client.nativeThread(directory: cwd, resume: nil)
        var updates = core.requests().makeAsyncIterator()
        try await core.send(PromptSubmission(text: "cmd: true", clientID: "live-review"))
        for _ in 0 ..< 2 {
            var pending: [AgentRequest] = []
            while pending.isEmpty { pending = try #require(await updates.next()) }
            guard case let .approval(approval) = pending[0].kind else { Issue.record("expected an approval"); return }
            let allow = try #require(approval.options.first { $0.role == .allowOnce })
            // The next command is auto-reviewed again and times out again before its request arrives.
            let answered = ContinuousClock.now
            _ = try await core.respond(to: pending[0].id, with: .choose(optionID: allow.id))
            while !pending.isEmpty { pending = try #require(await updates.next()) }
            #expect(ContinuousClock.now - answered < .seconds(1))
        }
        try await core.interrupt()
    }

    /// Needs the fake provider with `--review deny` and `approvals_reviewer = "auto_review"`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_REVIEW"] == "deny"))
    func deniedActionTakesOneApproval() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let core = try await client.nativeThread(directory: cwd, resume: nil)
        try await core.send(PromptSubmission(text: "cmd: true", clientID: "live-deny"))
        #expect(await eventually(timeout: .seconds(20)) { core.offerDenials() && core.activeTurnID == nil })
        var updates = core.requests().makeAsyncIterator()
        let request = try #require(await updates.next()?.first)
        guard case let .questions(questions) = request.kind else { Issue.record("expected a question"); return }
        let label = try #require(questions.first?.options.first?.label)
        _ = try await core.respond(to: request.id, with: .answer([AutoReviewDenials.questionID: [label]]))
        // The provider log of this turn holds the approval message for the agent.
        try await core.send(PromptSubmission(text: "after approval", clientID: "live-deny-2"))
        var conversation = Conversation()
        var changes = core.conversation().makeAsyncIterator()
        while conversation.items.count(where: { if case .turnEnded = $0.content { true } else { false } }) < 2 {
            conversation.apply(try #require(try await changes.next()))
        }
    }

    /// Needs a model catalog with `multi_agent_version` `v2` and the fake provider directive
    /// `tool: <namespace>.<name> <json>` (docs/research/codex.md#app-server-behavior).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEXKIT_LIVE_MULTI_AGENT"] != nil))
    func subagentListsStreamsAndStops() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let core = try await client.nativeThread(directory: cwd, resume: nil)

        var conversation = Conversation()
        var updates = core.conversation().makeAsyncIterator()
        func until(_ done: () -> Bool) async throws {
            while !done(), let update = try await updates.next() { conversation.apply(update) }
        }
        let spawn = #"tool: collaboration.spawn_agent {"task_name":"worker_one","message":"slow: 20","fork_turns":"none"}"#
        try await core.send(PromptSubmission(text: spawn, clientID: "live-spawn"))
        try await until { conversation.subagents.first?.agentType != nil }
        let subagent = try #require(conversation.subagents.first)
        #expect(subagent.description == "worker_one")
        #expect(subagent.state == .running)

        #expect(await eventually(timeout: .seconds(20)) {
            await core.subagentSnapshot(subagent).0.contains {
                if case let .assistantText(text) = $0.content { text.contains("chunk1") } else { false }
            }
        })
        #expect(try await core.interrupt(subagent: subagent).isEmpty)
        try await until { conversation.subagents.first?.isFinished == true }
        #expect(conversation.subagents.first?.state != .running)
    }

    @Test func rewindDropsTheTurnAndCompactionCompacts() async throws {
        let client = CodexClient(transport: UnixWebSocketTransport(codexHome: home))
        defer { client.stop() }
        client.start()
        let core = try await client.nativeThread(directory: cwd, resume: nil)

        var conversation = Conversation()
        var updates = core.conversation().makeAsyncIterator()
        func turnEnds() -> Int { conversation.items.count { if case .turnEnded = $0.content { true } else { false } } }
        func prompts() -> [UserPrompt] {
            conversation.items.compactMap { if case let .userPrompt(prompt) = $0.content { prompt } else { nil } }
        }
        func until(_ done: () -> Bool) async throws {
            while !done(), let update = try await updates.next() { conversation.apply(update) }
        }
        try await core.send(PromptSubmission(text: "first", clientID: "live-first"))
        try await until { turnEnds() >= 1 }
        try await core.send(PromptSubmission(text: "second", clientID: "live-second"))
        try await until { turnEnds() >= 2 }
        let second = try #require(prompts().first { $0.text == "second" })
        let secondID = try #require(conversation.items.first { if case let .userPrompt(prompt) = $0.content { prompt == second } else { false } }?.id)

        try await core.rewind(beforePrompt: secondID)
        try await until { prompts().map(\.text) == ["first"] && turnEnds() == 1 }
        let turns = try await client.request("thread/turns/list", ["threadId": .string(core.threadID)])
        #expect(turns["data"]?.arrayValue?.count == 1)

        try await core.compact()
        try await until {
            conversation.compacting == nil && conversation.items.contains { if case .compaction = $0.content { true } else { false } }
        }
    }
}
