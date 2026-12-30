import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Synchronization
import TestSupport
import Testing

/// Daemon double answering from the `resume-paged` fixture for one loaded thread.
private struct Daemon {
    let transport: FakeCodexTransport
    let client: CodexClient
    let threadID: String
    /// Methods answered with an error, and how many times.
    let failures: Failures
    /// Lines the client logged.
    let logs = Lines()
    /// `thread/read` results of threads other than `threadID`.
    let others = Others()
    /// Running unified-exec processes the daemon lists; `terminate` removes one.
    let terminals = Terminals()

    final class Terminals: Sendable {
        private let entries = Mutex<[JSONValue]>([])
        func set(_ list: [JSONValue]) { entries.withLock { $0 = list } }
        var list: JSONValue { .array(entries.withLock { $0 }) }
        func clear() { entries.withLock { $0 = [] } }
        /// Removes the process; false when the daemon did not run it.
        func terminate(_ process: JSONValue?) -> Bool {
            entries.withLock { entries in
                let count = entries.count
                entries.removeAll { $0["processId"] == process }
                return entries.count != count
            }
        }
    }

    final class Others: Sendable {
        private let threads = Mutex<[String: JSONValue]>([:])
        func set(_ id: String, _ thread: JSONValue) { threads.withLock { $0[id] = thread } }
        func thread(_ id: String) -> JSONValue? { threads.withLock { $0[id] } }
    }

    final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        func append(_ line: String) { lines.withLock { $0.append(line) } }
        func count(where match: (String) -> Bool) -> Int { lines.withLock { $0.count(where: match) } }
    }

    final class Failures: Sendable {
        private let counts = Mutex<[String: Int]>([:])
        func fail(_ method: String, times: Int = 1) { counts.withLock { $0[method] = times } }
        func take(_ method: String) -> Bool {
            counts.withLock { counts in
                guard let count = counts[method], count > 0 else { return false }
                counts[method] = count - 1
                return true
            }
        }
    }

    /// `extra` answers first; nil falls through to the fixture daemon.
    init(missingRolloutReplies: Int = 0, extra: FakeCodexTransport.Handler? = nil) throws {
        let fixture = try Fixture("resume-paged")
        let resume = try #require(fixture.result(of: "thread/resume"))
        let turns = try #require(fixture.result(of: "thread/turns/list"))
        let thread = try #require(resume["thread"]?["id"]?.stringValue)
        threadID = thread
        let misses = Mutex(missingRolloutReplies)
        // The daemon applies `thread/settings/update` to the thread that `thread/read` returns.
        let updatedModel = Mutex<JSONValue?>(nil)
        let failures = Failures()
        self.failures = failures
        let others = others
        let terminals = terminals
        transport = FakeCodexTransport { method, params in
            if failures.take(method) { return .error(code: -32603, message: "\(method) broke") }
            if let reply = extra?(method, params) { return reply }
            switch method {
            case "thread/loaded/list": return .result(["data": [.string(thread)]])
            case "thread/read" where params["threadId"]?.stringValue != thread:
                return .result(["thread": params["threadId"]?.stringValue.flatMap(others.thread) ?? .null])
            case "thread/read":
                guard case var .object(read)? = resume["thread"] else { return .result(["thread": .null]) }
                if let model = updatedModel.withLock({ $0 }) { read["model"] = model }
                return .result(["thread": .object(read)])
            case "thread/settings/update":
                if let model = params["model"] { updatedModel.withLock { $0 = model } }
                return .result([:])
            case "thread/start": return .result(resume)
            case "thread/resume":
                let miss = misses.withLock { count in
                    defer { count -= 1 }
                    return count > 0
                }
                return miss ? .error(code: -32600, message: "no rollout found for thread id \(thread)") : .result(resume)
            // Subagent threads have no finished turn yet.
            case "thread/turns/list" where params["threadId"]?.stringValue != thread:
                return .result(["data": [["id": "c1", "status": "inProgress", "items": []]], "nextCursor": .null])
            // The fixture page carries a cursor; the page after it is the last and empty.
            case "thread/turns/list": return .result(params["cursor"] == nil ? turns : ["data": [], "nextCursor": .null])
            case "model/list": return .result(["data": []])
            case "thread/backgroundTerminals/list": return .result(["data": terminals.list, "nextCursor": .null])
            case "thread/backgroundTerminals/terminate": return .result(["terminated": .bool(terminals.terminate(params["processId"]))])
            case "thread/backgroundTerminals/clean":
                terminals.clear()
                return .result([:])
            case "account/rateLimits/read": return .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            default: return .result([:])
            }
        }
        let logs = logs
        client = CodexClient(
            transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20),
            log: { line in logs.append(line) }
        )
    }

    func core() -> CodexThreadCore {
        CodexThreadCore(threadID: threadID, client: client, retryDelay: .milliseconds(10))
    }
}

private extension WireItem {
    var isUserMessage: Bool { if case .userMessage = body { true } else { false } }
}

/// An empty temporary directory for rollout files.
private struct RolloutHome {
    let url = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private func isComplete(_ update: ConversationUpdate) -> Bool {
    if case .reset(_, true) = update { true } else { false }
}

/// Collects the conversation of `core` into one `Conversation` in the background.
private final class Collected: Sendable {
    private final class Box: Sendable {
        let value = Mutex(Conversation())
        let reported = Mutex<[String: Notice]>([:])
    }

    private let box = Box()
    private let task: Task<Void, Never>

    init(_ core: CodexThreadCore) {
        let stream = core.conversation()
        let box = box
        task = Task {
            do {
                for try await update in stream {
                    let items = box.value.withLock { $0.apply(update); return $0.items }
                    box.reported.withLock { reported in
                        for case let (id, .notice(notice)) in items.map({ ($0.id, $0.content) }) { reported[id] = notice }
                    }
                }
            } catch {}
        }
    }

    deinit { task.cancel() }

    var conversation: Conversation { box.value.withLock { $0 } }

    func notice(_ id: String) -> Notice? {
        conversation.items.first { $0.id == id }.flatMap { if case let .notice(notice) = $0.content { notice } else { nil } }
    }

    /// The last notice `id` of any update. A retry can remove a notice before a poll of `notice` sees it.
    func reported(_ id: String) -> Notice? { box.reported.withLock { $0[id] } }

    var hasHistory: Bool { conversation.items.contains { if case .userPrompt = $0.content { true } else { false } } }
}

@Suite struct CodexThreadCoreTests {
    @Test(arguments: [false, true])
    func liveUsageCountsEachRequestOnceWithinItsTurn(review: Bool) async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        let feed = Collected(core)
        #expect(await eventually { feed.conversation.isComplete && feed.hasHistory })
        let thread = JSONValue.string(daemon.threadID)
        func usage(_ turn: String, _ total: Int) {
            func counts(_ scale: Int) -> JSONValue {
                ["inputTokens": .int(10 * scale), "cachedInputTokens": .int(4 * scale), "cacheWriteInputTokens": .int(scale),
                 "outputTokens": .int(5 * scale), "reasoningOutputTokens": .int(2 * scale), "totalTokens": .int(15 * scale)]
            }
            daemon.transport.notify("thread/tokenUsage/updated", [
                "threadId": thread, "turnId": .string(turn), "tokenUsage": ["last": counts(1), "total": counts(total)],
            ])
        }
        let completed = review ? "outer" : "live"
        usage("previous", 7)
        var turn: [String: JSONValue] = ["id": "live", "status": "inProgress"]
        if review { turn["rootTurnId"] = .string(completed) }
        daemon.transport.notify("turn/started", ["threadId": thread, "turn": .object(turn)])
        usage("live", 7)
        usage("live", 8)
        usage("live", 8)
        usage("previous", 7)
        usage("live", 9)
        daemon.transport.notify("turn/completed", ["threadId": thread, "turn": ["id": .string(completed), "status": "completed"]])
        #expect(await eventually { feed.conversation.items.last?.id == "turnEnd:" + completed })
        guard case .turnEnded(let end) = feed.conversation.items.last?.content else { Issue.record("Missing turn"); return }
        #expect(end.usage == TurnUsage(requests: 2, input: 20, cachedInput: 8, cacheWrite: 2, output: 10, reasoning: 4))
    }

    @Test func historyUsesLatestMatchingTurnTotals() async throws {
        let home = try RolloutHome()
        defer { home.remove() }
        let file = home.url.appending(path: "thread.jsonl")
        let daemon = try Daemon { method, params in
            if method == "thread/resume", let id = params["threadId"] {
                return .result(["thread": ["id": id, "path": .string(file.path)], "model": "mock-model"])
            }
            if method == "thread/turns/list" { return .result(["data": [["id": "saved", "status": "completed"]]]) }
            return nil
        }
        defer { daemon.client.stop() }
        let records = """
        {"type":"token_usage_record","payload":{"thread_id":"\(daemon.threadID)","turn_id":"saved","turn_token_usage":{"input_tokens":10,"output_tokens":5,"cached_input_tokens":0,"reasoning_output_tokens":0,"total_tokens":15}}}
        {"type":"token_usage_record","payload":{"thread_id":"\(daemon.threadID)","turn_id":"saved","turn_token_usage":{"input_tokens":50,"output_tokens":9,"cached_input_tokens":12,"reasoning_output_tokens":2,"total_tokens":59}}}
        {"type":"token_usage_record","payload":{"thread_id":"other","turn_id":"saved","turn_token_usage":{"input_tokens":30,"output_tokens":5,"cached_input_tokens":0,"reasoning_output_tokens":0,"total_tokens":35}}}

        """
        try Data(records.utf8).write(to: file)
        let core = daemon.core()
        let feed = Collected(core)
        #expect(await eventually {
            guard case .turnEnded(let end) = feed.conversation.items.last?.content else { return false }
            return end.usage == TurnUsage(requests: 2, input: 50, cachedInput: 12, output: 9, reasoning: 2)
        })
    }

    @Test func attachLoadsHistoryInPages() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        var iterator = core.conversation().makeAsyncIterator()
        var last: ConversationUpdate?
        while let update = try await iterator.next() {
            last = update
            if isComplete(update), case let .reset(items, _) = update, !items.isEmpty { break }
        }
        guard case let .reset(items, true)? = last else { Issue.record("no complete history"); return }
        #expect(items.contains { if case .userPrompt = $0.content { true } else { false } })
        let request = try #require(daemon.transport.requests("thread/turns/list").first)
        #expect(request["itemsView"] == "full")
        #expect(request["sortDirection"] == "desc")
        #expect(daemon.transport.requests("thread/turns/list").count == 2)
    }

    @Test func missingRolloutShowsEmptyThreadThenRetries() async throws {
        let daemon = try Daemon(missingRolloutReplies: 2)
        defer { daemon.client.stop() }
        let core = daemon.core()
        var iterator = core.conversation().makeAsyncIterator()
        var emptyCompletes = 0
        while let update = try await iterator.next() {
            guard case let .reset(items, true) = update else { continue }
            if items.isEmpty { emptyCompletes += 1 } else { break }
        }
        #expect(emptyCompletes == 1)
        #expect(daemon.transport.requests("thread/resume").count == 3)
    }

    /// A TUI thread before its first prompt has no rollout to resume, but the daemon knows its model and effort.
    @Test func statusShowsBeforeTheFirstTurn() async throws {
        let daemon = try Daemon(missingRolloutReplies: .max)
        defer { daemon.client.stop() }
        let core = daemon.core()
        var statuses = core.status().makeAsyncIterator()
        let status = try #require(await statuses.next())
        #expect(status.settings.first { $0.id == .model }?.current == "mock-model")
        #expect(status.settings.first { $0.id == .effort }?.current == "medium")
        #expect(!status.settings.contains { $0.id == .mode }, "the approval policy is unknown before the first turn")
        #expect(status.currentDirectory == "/private/tmp/cxlab/work")
    }

    /// Before the first turn the app holds no subscription, so no settings notification reports a change it made.
    @Test func settingChosenBeforeTheFirstTurnShows() async throws {
        let daemon = try Daemon(missingRolloutReplies: .max)
        defer { daemon.client.stop() }
        let core = daemon.core()
        var statuses = core.status().makeAsyncIterator()
        _ = try #require(await statuses.next())
        let model = Mutex<String?>(nil)
        let follow = Task {
            while let status = await statuses.next() {
                model.withLock { $0 = status.settings.first { $0.id == .model }?.current }
            }
        }
        defer { follow.cancel() }
        try await core.setSetting(.model, to: "gpt-6.1-sol")
        #expect(await eventually { model.withLock { $0 } == "gpt-6.1-sol" })
    }

    /// The status bar shows the resumed settings and token usage without waiting for the model catalog.
    @Test func statusComesFromTheResumeResultAndTokenUsage() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        var statuses = core.status().makeAsyncIterator()
        let status = try #require(await statuses.next())
        #expect(status.settings.first { $0.id == .mode }?.current == "auto")
        #expect(status.settings.first { $0.id == SettingsMapper.collaboration }?.current == "default")
        daemon.transport.notify("thread/tokenUsage/updated", [
            "threadId": .string(daemon.threadID), "turnId": "t1",
            "tokenUsage": [
                "total": ["totalTokens": 30, "inputTokens": 20, "cachedInputTokens": 0, "outputTokens": 10, "reasoningOutputTokens": 0],
                "last": ["totalTokens": 30, "inputTokens": 20, "cachedInputTokens": 0, "outputTokens": 10, "reasoningOutputTokens": 0],
                "modelContextWindow": 1000,
            ],
        ])
        var withTokens = try #require(await statuses.next())
        while withTokens.contextTokens == nil { withTokens = try #require(await statuses.next()) }
        #expect(withTokens.contextTokens == 30)
        #expect(withTokens.settings.first { $0.id == .model }?.current == "mock-model")
        daemon.transport.notify("thread/settings/updated", [
            "threadId": .string(daemon.threadID), "threadSettings": ["model": "other-model"],
        ])
        #expect(await eventually {
            var current = core.status().makeAsyncIterator()
            guard let next = await current.next(), next.setting(.model)?.current == "other-model" else { return false }
            return next.contextWindowSize == nil && next.contextUsedPercentage == nil
        })
    }

    @Test func resumedContextUsesLatestSavedCountWithoutReplay() async throws {
        let home = try RolloutHome()
        defer { home.remove() }
        let file = home.url.appending(path: "thread.jsonl")
        let records = #"""
        {"type":"turn_context","payload":{"model":"mock-model"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":210000},"model_context_window":250000}}}
        {"type":"compacted","payload":{}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":10000},"model_context_window":250000}}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":62500}}}}
        {"type":"event_msg","payload":{"type":"token_count","info":null}}
        {"type":"event_msg","payload":{"type":"task_complete"}}
        {"type":"turn_context","payload":{"model":"mock-model"}}
        {"type":"event_msg","payload":{"type":"token_count","info":
        """#
        try Data(records.utf8).write(to: file)
        let daemon = try Daemon { method, params in
            guard method == "thread/resume", let id = params["threadId"] else { return nil }
            return .result(["thread": ["id": id, "path": .string(file.path)], "model": "mock-model"])
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        #expect(await eventually {
            var stream = core.status().makeAsyncIterator()
            guard let status = await stream.next() else { return false }
            return status.contextTokens == 62_500 && status.contextUsedPercentage == 25
        })
    }

    @Test(arguments: [false, true])
    func forkLoadsIndependentHistory(atPrompt: Bool) async throws {
        let resume = try #require(try Fixture("resume-paged").result(of: "thread/resume"))
        let daemon = try Daemon { method, params in
            if method == "thread/fork" { return .result(resume) }
            guard method == "thread/turns/list", params["threadId"] == "source" else { return nil }
            if params["cursor"] == "older" {
                return .result(["data": [["id": "previous", "status": "completed"]]])
            }
            let target: JSONValue = ["id": "selected", "status": "completed", "items": [["type": "userMessage", "id": "p"]]]
            return .result(["data": [target], "nextCursor": "older"])
        }
        defer { daemon.client.stop() }
        let (core, _) = try await daemon.client.forkThread(directory: "/work", source: "source", beforePrompt: atPrompt ? "p" : nil,
                                                           model: "custom", effort: "high")
        #expect(core.threadID == daemon.threadID)
        let request = try #require(daemon.transport.requests("thread/fork").first)
        #expect(request["threadId"] == "source")
        #expect(request["model"] == "custom")
        #expect(request["config"]?["model_reasoning_effort"] == "high")
        #expect(request["lastTurnId"]?.stringValue == (atPrompt ? "previous" : nil))
        #expect(daemon.transport.requests("thread/revert").isEmpty)
    }

    @Test func forkRejectsSteerWithoutDroppingEarlierMessages() async throws {
        let daemon = try Daemon { method, _ in
            guard method == "thread/turns/list" else { return nil }
            let items: JSONValue = [["type": "userMessage", "id": "original"], ["type": "userMessage", "id": "steer"]]
            return .result(["data": [["id": "turn", "status": "completed", "items": items]]])
        }
        defer { daemon.client.stop() }
        await #expect(throws: AgentError.self) {
            try await daemon.client.forkThread(directory: "/work", source: "source", beforePrompt: "steer")
        }
        #expect(daemon.transport.requests("thread/fork").isEmpty)
        #expect(daemon.transport.requests("thread/start").isEmpty)
    }

    @Test func forkRejectsMissingPromptAndReusedIdentity() async throws {
        let daemon = try Daemon { method, _ in
            if method == "thread/fork" { return .result(["thread": ["id": "source"]]) }
            return nil
        }
        defer { daemon.client.stop() }
        await #expect(throws: AgentError.self) {
            try await daemon.client.forkThread(directory: "/work", source: "source", beforePrompt: "missing")
        }
        #expect(daemon.transport.requests("thread/fork").isEmpty)
        await #expect(throws: AgentError.self) {
            try await daemon.client.forkThread(directory: "/work", source: "source", beforePrompt: nil)
        }
    }

    @Test func resumedModelKeepsFreshWindow() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        let latest = Mutex(SessionStatus())
        let follow = Task {
            for await status in core.status() { latest.withLock { $0 = status } }
        }
        defer { follow.cancel() }
        try #require(await eventually { latest.withLock { $0.setting(.model)?.current == "mock-model" } })
        let home = try RolloutHome()
        defer { home.remove() }
        let file = home.url.appending(path: "old.jsonl")
        let saved = #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":99},"model_context_window":1000}}}"#
        try Data((saved + "\n").utf8).write(to: file)
        let thread: JSONValue = ["id": .string(daemon.threadID), "path": .string(file.path)]
        // The attach lists the loaded threads before and after the resume; only the second answer is held back.
        let listings = Mutex(0)
        daemon.transport.setHandler { method, _ in
            switch method {
            case "thread/resume": .result(["thread": thread, "model": "other-model"])
            case "thread/loaded/list":
                listings.withLock { $0 += 1; return $0 } == 1 ? .result(["data": []]) : nil
            default: .result(["data": []])
            }
        }
        daemon.transport.dropConnections()
        try #require(await eventually { daemon.transport.requests("thread/loaded/list").count == 2 })
        let request = try #require(daemon.transport.sent.last { $0["method"] == "thread/loaded/list" }?["id"])
        let usage = try #require(try Fixture("resume-paged").notifications.first { $0.0 == "thread/tokenUsage/updated" })
        daemon.transport.notify(usage.0, usage.1)
        try #require(await eventually { latest.withLock { $0.contextWindowSize == 258_400 } })
        daemon.transport.push(["id": request, "result": ["data": []]])
        try #require(await eventually { latest.withLock { $0.setting(.model)?.current == "other-model" } })
        #expect(latest.withLock { $0.contextWindowSize } == 258_400)
        #expect(latest.withLock { $0.contextTokens } == 1050)
    }

    @Test(arguments: [false, true])
    func nativePermissionsSwitchReviewersWithoutResettingSandbox(resuming: Bool) async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: resuming ? daemon.threadID : nil)
        var statuses = core.status().makeAsyncIterator()
        let initial = try #require(await statuses.next()?.setting(.mode))
        #expect(initial.current == "auto")
        #expect(initial.options.contains { $0.id == "auto-review" })

        try await core.setSetting(.mode, to: "auto-review")
        let thread: JSONValue = .string(daemon.threadID)
        #expect(daemon.transport.requests("thread/settings/update") == [
            ["threadId": thread, "approvalsReviewer": "auto_review"]
        ])
        daemon.transport.notify("thread/settings/updated", [
            "threadId": thread,
            "threadSettings": ["approvalPolicy": "on-request", "approvalsReviewer": "auto_review",
                               "sandboxPolicy": ["type": "workspaceWrite", "excludeSlashTmp": true]],
        ])
        #expect(await eventually {
            var current = core.status().makeAsyncIterator()
            return await current.next()?.setting(.mode)?.current == "auto-review"
        })
        try await core.setSetting(.mode, to: "auto")
        #expect(daemon.transport.requests("thread/settings/update").last == ["threadId": thread, "approvalsReviewer": "user"])
    }

    @Test func runningShellContributesActivityWhenHistoryOmitsCommand() async throws {
        let daemon = try Daemon { method, _ in
            guard method == "thread/turns/list" else { return nil }
            return .result(["data": [["id": "older", "status": "completed", "items": []]]])
        }
        defer { daemon.client.stop() }
        daemon.terminals.set([["itemId": "call", "processId": "77", "command": "sleep 60", "cwd": "/repo/topic"]])
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        #expect(await eventually {
            var statuses = core.status().makeAsyncIterator()
            let status = await statuses.next()
            return status?.recentDirectories == ["/repo/topic"] && status?.currentDirectory == "/private/tmp/cxlab/work"
        })
    }

    @Test func nativeStatusSeparatesThreadDirectoryFromToolActivity() async throws {
        let daemon = try Daemon { method, _ in
            guard method == "thread/turns/list" else { return nil }
            return .result(["data": [["id": "older", "status": "completed", "items": [
                ["type": "commandExecution", "id": "first", "command": "pwd", "cwd": "/repo", "status": "completed"],
                ["type": "commandExecution", "id": "last", "command": "pwd", "cwd": "/repo/topic", "status": "completed"],
            ]]]])
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        let latest = Mutex(SessionStatus())
        let follow = Task {
            for await status in core.status() { latest.withLock { $0 = status } }
        }
        defer { follow.cancel() }
        #expect(await eventually { latest.withLock { $0.recentDirectories == ["/repo/topic", "/repo"] } })
        let original = try #require(core.settingsContext.directory)
        #expect(latest.withLock { $0.currentDirectory } == original)
        let thread = JSONValue.string(daemon.threadID)
        daemon.transport.notify("item/started", ["threadId": thread, "turnId": "new", "item": [
            "type": "commandExecution", "id": "live", "command": "pwd", "cwd": "/repo/other", "status": "inProgress",
        ]])
        #expect(await eventually { latest.withLock { $0.recentDirectories?.first == "/repo/other" } })
        #expect(latest.withLock { $0.currentDirectory } == original)
        daemon.transport.notify("item/completed", ["threadId": thread, "turnId": "new", "item": [
            "type": "fileChange", "id": "file", "status": "completed",
            "changes": [["path": "/repo/edited/File.swift", "kind": ["type": "add"]]],
        ]])
        #expect(await eventually { latest.withLock { $0.recentDirectories?.first == "/repo/edited" } })
        #expect(latest.withLock { $0.currentDirectory } == original)
        daemon.transport.notify("thread/settings/updated", [
            "threadId": thread, "threadSettings": ["cwd": "/repo/moved", "approvalPolicy": "on-request"],
        ])
        #expect(await eventually { latest.withLock { $0.currentDirectory == "/repo/moved" } })
        #expect(core.settingsContext.directory == "/repo/moved")
        #expect(latest.withLock { $0.recentDirectories } == ["/repo/edited", "/repo/other", "/repo/topic", "/repo"])
    }

    @Test func statusTracksIdleTimeAcrossHistoryAndLiveTurns() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        let page = try #require(try Fixture("resume-paged").result(of: "thread/turns/list")).decode(WirePage<WireTurn>.self)
        let completed = try #require(page.data.first?.completedAt)
        let idle = Mutex<TimeInterval?>(nil)
        let follow = Task {
            for await status in core.status() {
                idle.withLock { $0 = status.idleSince?.timeIntervalSince1970 }
            }
        }
        defer { follow.cancel() }
        #expect(await eventually { idle.withLock { $0 } == completed })
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "inProgress"]])
        #expect(await eventually { idle.withLock { $0 } == nil })
        daemon.transport.notify("turn/completed", [
            "threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "completed", "completedAt": 200],
        ])
        #expect(await eventually { idle.withLock { $0 } == 200 })
    }

    /// A prompt sent at launch, before the attach subscribed the connection, waits for `thread/resume`: the daemon sends
    /// the items of a turn to subscribed clients only, so the chat would never show the prompt or its reply.
    @Test func promptAtLaunchWaitsForTheSubscription() async throws {
        let order = Mutex<[String]>([])
        let daemon = try Daemon(extra: { method, _ in
            if method == "thread/resume" || method == "turn/start" { order.withLock { $0.append(method) } }
            return nil
        })
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/resume", times: 3)
        let core = daemon.core()
        try await core.send(PromptSubmission(text: "hi", files: [], clientID: "c1"))
        #expect(order.withLock { $0 } == ["thread/resume", "turn/start"], "the failed resumes come first")
    }

    @Test func explicitDeliveryOverridesSubagentWaitHeuristic() async throws {
        let home = try RolloutHome()
        defer { home.remove() }
        let file = home.url.appending(path: "thread.jsonl")
        let queue = Queue()
        queue.set([Queue.entry("earlier", "already queued", client: "previous")])
        let daemon = try Daemon { method, params in
            if method == "thread/queue/list" { return .result(queue.list) }
            if method == "thread/queue/delete" { return .result(queue.delete(params["queuedSubmissionId"])) }
            guard method == "thread/start" else { return nil }
            return .result(["thread": ["id": "root", "path": .string(file.path)], "model": "mock-model"])
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        try await core.send(PromptSubmission(text: "start"))
        daemon.transport.notify("turn/started", ["threadId": "root", "turn": ["id": "u1", "status": "inProgress"]])
        try #require(await eventually { core.activeTurnID == "u1" })

        let wait = #"""
        {"type":"turn_context","payload":{"turn_id":"u1"}}
        {"type":"response_item","payload":{"type":"function_call","namespace":"collaboration","name":"wait_agent","call_id":"w"}}
        {"type":"token_usage_record","payload":{}}

        """#
        try Data(wait.utf8).write(to: file)
        try await core.send(PromptSubmission(text: "now", clientID: "c1"))
        var queued = PromptSubmission(text: "after turn", clientID: "queued")
        queued.delivery = .queue
        try await core.submitNative(queued, immediately: false)
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"w"}}"#
        try Data((wait + output + "\n").utf8).write(to: file)
        var followUp = PromptSubmission(text: "steer", clientID: "follow-up")
        followUp.delivery = .steer
        try await core.submitNative(followUp, immediately: false)
        try await core.send(PromptSubmission(text: "later", clientID: "c2"))
        try Data(wait.replacingOccurrences(of: "u1", with: "old").utf8).write(to: file)
        try await core.send(PromptSubmission(text: "later", clientID: "c3"))
        #expect(daemon.transport.requests("thread/queue/delete").isEmpty)
        let steers = daemon.transport.requests("turn/steer")
        #expect(steers.map { $0["clientUserMessageId"] } == ["c1", "follow-up"])
        #expect(steers.first?["expectedTurnId"] == "u1")
        #expect(daemon.transport.requests("thread/queue/add").map { $0["clientUserMessageId"] } == ["queued", "c2", "c3"])
    }

    @Test func subagentWaitUsesExplicitTurnBeforeContext() {
        let call = #"{"type":"response_item","payload":{"type":"function_call","namespace":"collaboration","name":"wait_agent","internal_chat_message_metadata_passthrough":{"turn_id":"u2"}}}"#
        let context = #"{"type":"turn_context","payload":{"turn_id":"u1"}}"#
        #expect(RolloutTail.waitingForSubagents(in: Data((call + "\n").utf8), turnID: "u2"))
        #expect(!RolloutTail.waitingForSubagents(in: Data((context + "\n" + call + "\n").utf8), turnID: "u1"))
    }

    @Test func resumedSendNowTargetsNewestTurnOnEverySend() async throws {
        let daemon = try Daemon { method, _ in
            if method == "thread/queue/list" { return .result(Queue().list) }
            guard method == "thread/turns/list" else { return nil }
            return .result(["data": [
                ["id": "current", "status": "inProgress", "items": []],
                ["id": "done", "status": "completed", "items": []],
                ["id": "old", "status": "inProgress", "items": []],
            ]])
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        _ = core.status()
        try #require(await eventually { core.activeTurnID != nil })
        try await core.sendNow(PromptSubmission(text: "first"))
        try await core.sendNow(PromptSubmission(text: "second"))
        #expect(daemon.transport.requests("turn/steer").map { $0["expectedTurnId"] } == ["current", "current"])
    }

    @Test func explicitDeliveryUsesStartReplyBeforeTurnNotification() async throws {
        let daemon = try Daemon { method, _ in
            if method == "turn/start" { return .result(["turn": ["id": "early", "status": "inProgress"]]) }
            if method == "thread/queue/list" { return .result(Queue().list) }
            return nil
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        try await core.send(.init(text: "first", delivery: .steer))
        try await core.send(.init(text: "later", clientID: "next", delivery: .queue))
        try await core.send(.init(text: "now", delivery: .steer))
        #expect(daemon.transport.requests("turn/start").count == 1)
        #expect(daemon.transport.requests("thread/queue/add").first?["clientUserMessageId"] == "next")
        #expect(daemon.transport.requests("turn/steer").first?["expectedTurnId"] == "early")
    }

    @Test func nativePromptQueuesByDefaultAndSendNowSteersRunningTurn() async throws {
        let daemon = try queueDaemon(Queue())
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        try await core.send(PromptSubmission(text: "hi", clientID: "c1"))
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "inProgress"]])
        try #require(await eventually { core.activeTurnID == "u1" })
        try await core.send(PromptSubmission(text: "more", clientID: "c2"))
        #expect(daemon.transport.requests("turn/steer").isEmpty)
        #expect(daemon.transport.requests("thread/queue/add").first?["clientUserMessageId"] == "c2")
        try await core.sendNow(PromptSubmission(text: "immediate", clientID: "c3"))
        #expect(daemon.transport.requests("turn/steer").first?["expectedTurnId"] == "u1")
        #expect(daemon.transport.requests("turn/steer").first?["clientUserMessageId"] == "c3")
    }

    @Test(arguments: [false, true])
    func fastModeStartsFromReportedTier(resuming: Bool) async throws {
        let fixture = try Fixture("resume-paged")
        guard case var .object(fields)? = fixture.result(of: "thread/resume") else {
            Issue.record("Missing resume fixture")
            return
        }
        fields["serviceTier"] = "priority"
        let reply = JSONValue.object(fields)
        let daemon = try Daemon(extra: { method, _ in
            method == "thread/start" || method == "thread/resume" ? .result(reply) : nil
        })
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: resuming ? daemon.threadID : nil)
        var statuses = core.status().makeAsyncIterator()
        #expect(await statuses.next()?.fastMode == true)
        try await core.submitNative(.init(text: "/fast", clientID: "one"), immediately: false)
        #expect(daemon.transport.requests("thread/settings/update").first?["serviceTier"] == .null)
    }

    @Test func fastModeFollowsThreadUpdatesWithoutStartingATurn() async throws {
        let daemon = try Daemon(extra: { method, _ in
            guard method == "model/list" else { return nil }
            return .result(["data": [["id": "one", "model": "mock-model", "serviceTiers": [["id": "priority"]]]]])
        })
        defer { daemon.client.stop() }
        let core = daemon.core()
        var statuses = core.status().makeAsyncIterator()
        _ = await statuses.next()
        try #require(await eventually {
            var current = core.status().makeAsyncIterator()
            return await current.next()?.setting(.fastMode)?.current == "off"
        })
        let thread: JSONValue = .string(daemon.threadID)
        #expect(CodexThreadCore.nativeControl(SlashCommand("fast")))
        try await core.submitNative(.init(text: "/fast", clientID: "one"), immediately: false)
        try await core.submitNative(.init(text: "/fast", clientID: "two"), immediately: false)
        daemon.transport.notify("thread/settings/updated", [
            "threadId": thread, "threadSettings": ["model": "mock-model", "serviceTier": "priority"],
        ])
        try #require(await eventually {
            var current = core.status().makeAsyncIterator()
            return await current.next()?.fastMode == true
        })
        #expect(daemon.transport.requests("thread/settings/update") == [
            ["threadId": thread, "serviceTier": "priority"], ["threadId": thread, "serviceTier": .null],
        ])
        #expect(daemon.transport.requests("turn/start").isEmpty)
    }

    @Test func lateFastModeReplyKeepsReportedTier() async throws {
        let daemon = try Daemon(extra: { method, _ in
            guard method == "model/list" else { return nil }
            return .result(["data": [["id": "one", "model": "mock-model", "serviceTiers": [["id": "priority"]]]]])
        })
        defer { daemon.client.stop() }
        let core = daemon.core()
        var statuses = core.status().makeAsyncIterator()
        _ = await statuses.next()
        try #require(await eventually {
            var current = core.status().makeAsyncIterator()
            return await current.next()?.setting(.fastMode)?.current == "off"
        })
        daemon.transport.setHandler { method, _ in method == "thread/settings/update" ? nil : .result([:]) }
        let toggle = Task { try await core.setFastMode("on") }
        defer { toggle.cancel() }
        try #require(await eventually { !daemon.transport.requests("thread/settings/update").isEmpty })
        let id = try #require(daemon.transport.sent.last { $0["method"] == "thread/settings/update" }?["id"])
        daemon.transport.notify("thread/settings/updated", [
            "threadId": .string(daemon.threadID), "threadSettings": ["model": "other-model", "serviceTier": .null],
        ])
        try #require(await eventually {
            var current = core.status().makeAsyncIterator()
            return await current.next()?.setting(.model)?.current == "other-model"
        })
        daemon.transport.push(["id": id, "result": [:]])
        _ = try await toggle.value
        var latest = core.status().makeAsyncIterator()
        #expect(await latest.next()?.fastMode == false)
    }

    @Test func mediaUsesActiveModelForFirstTurnQueueAndSteer() async throws {
        let daemon = try Daemon(extra: { method, _ in
            switch method {
            case "model/list": .result(["data": [
                ["id": "one", "model": "mock-model", "hidden": true, "inputModalities": ["text", "image", "audio"]],
                ["id": "two", "model": "other-model", "inputModalities": ["text"]],
            ]])
            case "thread/queue/list": .result(["data": []])
            default: nil
            }
        })
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        let files = ["a.MP3", "b.png", "c.mp4", "d.webm", "e.pcm"].map { URL(filePath: "/w/" + $0) }
        let expected: JSONValue = [
            ["type": "text", "text": "inspect\n/w/c.mp4\n/w/e.pcm", "text_elements": []],
            ["type": "localAudio", "path": "/w/a.MP3"], ["type": "localImage", "path": "/w/b.png"],
            ["type": "localAudio", "path": "/w/d.webm"],
        ]
        try await core.submitNative(.init(text: "inspect", files: files, clientID: "one"), immediately: false)
        let catalog = try #require(daemon.transport.requests("model/list").first)
        #expect(catalog["includeHidden"] == true)
        #expect(catalog["modelProvider"] == "fake")
        #expect(!core.settingsContext.models.contains("mock-model"))
        #expect(daemon.transport.requests("turn/start").first?["input"] == expected)
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "inProgress"]])
        try #require(await eventually { core.activeTurnID == "u1" })
        try await core.send(.init(text: "inspect", files: files, clientID: "two"))
        #expect(daemon.transport.requests("thread/queue/add").first?["input"] == expected)
        try await core.submitNative(.init(text: "inspect", files: files, clientID: "three"), immediately: true)
        #expect(daemon.transport.requests("turn/steer").first?["input"] == expected)
        daemon.transport.notify("thread/settings/updated", [
            "threadId": .string(daemon.threadID), "threadSettings": ["model": "other-model"],
        ])
        try #require(await eventually {
            var statuses = core.status().makeAsyncIterator()
            return await statuses.next()?.setting(.model)?.current == "other-model"
        })
        try await core.send(.init(text: "", files: files, clientID: "four"))
        #expect(daemon.transport.requests("thread/queue/add").last?["input"] == [
            ["type": "text", "text": "/w/a.MP3\n/w/b.png\n/w/c.mp4\n/w/d.webm\n/w/e.pcm", "text_elements": []],
        ])
    }

    @Test func missingMediaMetadataKeepsLegacyImageAndPathInputs() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        let files = [URL(filePath: "/w/a.wav"), URL(filePath: "/w/b.png")]
        try await core.send(.init(text: "", files: files))
        #expect(daemon.transport.requests("turn/start").first?["input"] == [
            ["type": "text", "text": "/w/a.wav", "text_elements": []], ["type": "localImage", "path": "/w/b.png"],
        ])
    }

    @Test func remoteURLCannotBecomeLocalAudio() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: nil)
        let url = try #require(URL(string: "https://example.org/file.wav"))
        await #expect(throws: AgentError.self) { try await core.sendNow(.init(text: "", files: [url])) }
        #expect(daemon.transport.requests("turn/start").isEmpty)
    }

    @Test func restoredAudioKeepsOrderAndRequiresReadableFiles() throws {
        let audio = URL(filePath: #filePath)
        let image = URL(filePath: "/w/b.png")
        let item: JSONValue = ["id": "u", "type": "userMessage", "content": [
            ["type": "localAudio", "path": .string(audio.path)], ["type": "localImage", "path": .string(image.path)],
            ["type": "localAudio", "path": .string(audio.path)],
        ]]
        guard case let .userPrompt(prompt) = ItemMapper.map(try item.decode(WireItem.self)).content else {
            Issue.record("Missing prompt")
            return
        }
        #expect(try prompt.restoredAttachments(images: [image]) == [audio, image, audio])
        var missing = prompt
        missing.audio = [.init(path: "/missing/recording.wav", index: 0)]
        #expect(throws: AgentError.self) { try missing.restoredAttachments(images: [image]) }
    }

    @Test func audioSurvivesQueueAndTranscriptReplay() throws {
        let inputs: JSONValue = [
            ["type": "localAudio", "path": "/w/a.wav"], ["type": "audio", "fileId": "id"],
            ["type": "audio", "url": "data:audio/wav;base64,AAAA"],
        ]
        let entry: JSONValue = ["id": "q", "input": inputs]
        #expect(ItemMapper.queuedPrompt(try entry.decode(WireQueuedSubmission.self)).fileCount == 3)
        let item: JSONValue = ["id": "u", "type": "userMessage", "content": inputs]
        guard case let .userPrompt(prompt) = ItemMapper.map(try item.decode(WireItem.self)).content else {
            Issue.record("Missing prompt")
            return
        }
        #expect(prompt.hasAttachments)
        #expect(prompt.audio?.map(\.path) == ["/w/a.wav", nil, nil])
        #expect(prompt.text.isEmpty)
    }

    @Test func promptStartsTurnOrQueuesBehindRunningTurn() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        try await core.send(PromptSubmission(text: "hi", files: [URL(filePath: "/w/a.png"), URL(filePath: "/w/b.txt")], clientID: "c1"))
        let start = try #require(daemon.transport.requests("turn/start").first)
        #expect(start["clientUserMessageId"] == "c1")
        #expect(start["input"] == [
            ["type": "text", "text": "hi\n/w/b.txt", "text_elements": []], ["type": "localImage", "path": "/w/a.png"],
        ])
        // The daemon delivers thread events only after `thread/resume`; wait for the attach to finish.
        var updates = core.conversation().makeAsyncIterator()
        while let update = try await updates.next() {
            if case let .reset(items, true) = update, !items.isEmpty { break }
        }
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "u1" })
        try await core.send(PromptSubmission(text: "more", clientID: "c2"))
        #expect(daemon.transport.requests("turn/steer").isEmpty)
        #expect(daemon.transport.requests("thread/queue/add") == [[
            "threadId": .string(daemon.threadID), "input": [["type": "text", "text": "more", "text_elements": []]],
            "clientUserMessageId": "c2",
        ]])
        #expect(daemon.transport.requests("thread/queue/start").isEmpty, "the daemon drains the queue after the turn")
    }

    /// Server queue double: `thread/queue/list` answers the entries set, `delete` removes one.
    private final class Queue: Sendable {
        private let entries = Mutex<[JSONValue]>([])
        func set(_ list: [JSONValue]) { entries.withLock { $0 = list } }
        var list: JSONValue { ["data": .array(entries.withLock { $0 }), "nextCursor": .null] }
        func delete(_ id: JSONValue?) -> JSONValue {
            entries.withLock { entries in
                let count = entries.count
                entries.removeAll { $0["id"] == id }
                return ["deleted": .bool(entries.count != count)]
            }
        }

        static func entry(_ id: String, _ text: String, client: String?, image: Bool = false) -> JSONValue {
            var input: [JSONValue] = [["type": "text", "text": .string(text), "text_elements": []]]
            if image { input.append(["type": "localImage", "path": "/w/a.png"]) }
            return ["id": .string(id), "clientUserMessageId": client.map(JSONValue.string) ?? .null, "input": .array(input),
                    "responsesapiClientMetadata": .null]
        }
    }

    private func queueDaemon(_ queue: Queue) throws -> Daemon {
        try Daemon(extra: { method, params in
            switch method {
            case "thread/queue/list": .result(queue.list)
            case "thread/queue/delete": .result(queue.delete(params["queuedSubmissionId"]))
            default: nil
            }
        })
    }

    /// Q12 Queued Prompts: the conversation lists the server queue after the attach and after each change; the drained
    /// entry leaves the queue and starts a turn whose prompt carries its client id.
    @Test func queueFollowsTheServerAndDrainsIntoAPromptWithTheClientID() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q0", "from the CLI", client: nil)])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        defer { withExtendedLifetime(core) {} }
        #expect(await eventually { collected.conversation.queuedPrompts == [QueuedPrompt(id: "q0", text: "from the CLI")] })
        queue.set([
            Queue.entry("q0", "from the CLI", client: nil), Queue.entry("q1", "also check tests", client: "c2", image: true),
        ])
        daemon.transport.notify("thread/queue/changed", ["threadId": .string(daemon.threadID)])
        #expect(await eventually {
            collected.conversation.queuedPrompts.last == QueuedPrompt(id: "q1", text: "also check tests", clientID: "c2", fileCount: 1)
        })
        queue.set([])
        daemon.transport.notify("thread/queue/changed", ["threadId": .string(daemon.threadID)])
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u2", "status": "inProgress"]])
        daemon.transport.notify("item/started", [
            "threadId": .string(daemon.threadID), "turnId": "u2",
            "item": ["type": "userMessage", "id": "m2", "clientId": "c2", "content": [["type": "text", "text": "also check tests"]]],
        ])
        #expect(await eventually { collected.conversation.queuedPrompts.isEmpty })
        #expect(await eventually {
            collected.conversation.items.contains { $0.id == "m2" && { if case let .userPrompt(p) = $0.content { p.clientID == "c2" } else { false } }($0) }
        })
        // A queue change of another thread reads nothing.
        let reads = daemon.transport.requests("thread/queue/list").count
        daemon.transport.notify("thread/queue/changed", ["threadId": "other"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(daemon.transport.requests("thread/queue/list").count == reads)
    }

    @Test func recallLeavesIdenticalEarlierPromptAndRunningTurnAlone() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "same", client: "c1"), Queue.entry("q2", "same", client: "c2")])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.recallQueued(clientID: "c2")
        await #expect(throws: AgentError.self) { try await core.recallQueued(clientID: "c2") }
        #expect(daemon.transport.requests("thread/queue/delete").map { $0["queuedSubmissionId"] } == ["q2"])
        #expect(daemon.transport.requests("turn/interrupt").isEmpty)
    }

    @Test func discardRejectsChangedDollarText() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "inspect /HOME/docs", client: "c1")])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        await #expect(throws: AgentError.self) { try await core.discardQueuedPrompts(matching: ["inspect $HOME/docs"]) }
        #expect(daemon.transport.requests("thread/queue/delete").isEmpty)
    }

    @Test func discardDeletesEveryListedEntry() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "one", client: "c1"), Queue.entry("q2", "two", client: "c2")])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.discardQueuedPrompts()
        #expect(daemon.transport.requests("thread/queue/delete").map { $0["queuedSubmissionId"] } == ["q1", "q2"])
    }

    /// Send now, as Claude Code `chat:sendNow`: every queued entry leaves the queue and steers into the running turn with
    /// its input and client id, oldest first, then the prompt; an entry the daemon started meanwhile goes out once.
    @Test func sendNowSteersTheQueueThenThePromptIntoTheRunningTurn() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "one", client: "c1", image: true), Queue.entry("q2", "two", client: nil)])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u4", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "u4" })
        try await core.sendNow(PromptSubmission(text: "now", clientID: "c3"))
        #expect(daemon.transport.requests("thread/queue/delete").map { $0["queuedSubmissionId"] } == ["q1", "q2"])
        let steers = daemon.transport.requests("turn/steer")
        #expect(steers.map { $0["expectedTurnId"] } == ["u4", "u4", "u4"])
        #expect(steers.map { $0["input"]?.arrayValue?.first?["text"] } == ["one", "two", "now"])
        #expect(steers[0]["input"]?.arrayValue?.last == ["type": "localImage", "path": "/w/a.png"])
        #expect(steers[0]["clientUserMessageId"] == "c1" && steers[2]["clientUserMessageId"] == "c3")
        #expect(daemon.transport.requests("turn/start").isEmpty && daemon.transport.requests("thread/queue/add").isEmpty)

        // Started by the daemon before its delete: not sent again.
        let raced = try Daemon(extra: { method, _ in
            switch method {
            case "thread/queue/list": .result(["data": [Queue.entry("q5", "drained", client: "c5")], "nextCursor": .null])
            case "thread/queue/delete": .result(["deleted": false])
            default: nil
            }
        })
        defer { raced.client.stop() }
        let (racedCore, _) = try await attached(raced)
        await #expect(throws: AgentError.self) { try await racedCore.recallQueued(clientID: "c5") }
        #expect(raced.transport.requests("turn/interrupt").isEmpty)
        try await racedCore.sendNow(nil)
        #expect(raced.transport.requests("turn/steer").isEmpty && raced.transport.requests("turn/start").isEmpty)
    }

    /// Idle, send now starts a turn with the first queued entry; the rest and the prompt follow through `turn/start`,
    /// which joins the turn the daemon runs by then (Q12).
    @Test func sendNowWhileIdleStartsATurn() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "one", client: "c1")])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.sendNow(PromptSubmission(text: "now", clientID: "c2"))
        #expect(daemon.transport.requests("turn/steer").isEmpty)
        let starts = daemon.transport.requests("turn/start")
        #expect(starts.map { $0["clientUserMessageId"] } == ["c1", "c2"])
        #expect(queue.list["data"] == [])
    }

    /// The daemon drains nothing after an interrupted turn; the core starts the queue once the turn ended.
    @Test func interruptStartsTheQueueOnceTheTurnEnded() async throws {
        let queue = Queue()
        queue.set([Queue.entry("q1", "next", client: "c1")])
        let daemon = try queueDaemon(queue)
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        #expect(await eventually { !collected.conversation.queuedPrompts.isEmpty })
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u3", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "u3" })
        try await core.interrupt()
        try await Task.sleep(for: .milliseconds(100))
        #expect(daemon.transport.requests("thread/queue/start").isEmpty, "the turn still runs")
        daemon.transport.notify("turn/completed", ["threadId": .string(daemon.threadID), "turn": ["id": "u3", "status": "interrupted"]])
        #expect(await eventually { daemon.transport.requests("thread/queue/start") == [["threadId": .string(daemon.threadID)]] })
    }

    @Test func requestsAppearAndLeaveOnResolveOrDisconnect() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = daemon.core()
        let requests = core.requests()
        var iterator = requests.makeAsyncIterator()
        #expect(await iterator.next() == [])
        let approval: JSONValue = [
            "id": 9, "method": "item/commandExecution/requestApproval",
            "params": ["threadId": .string(daemon.threadID), "turnId": "u1", "itemId": "c", "command": "ls"],
        ]
        daemon.transport.push(approval)
        #expect(await iterator.next()?.count == 1)
        daemon.transport.notify("serverRequest/resolved", ["threadId": .string(daemon.threadID), "requestId": 9])
        #expect(await iterator.next() == [])
        daemon.transport.push(approval)
        let id = try #require(await iterator.next()?.first?.id)
        #expect(try await core.respond(to: id, with: .deny(message: "")) == .accepted)
        #expect(await iterator.next() == [])
        #expect(daemon.transport.sent.contains { $0["id"] == 9 && $0["result"]?["decision"] == "decline" })
        daemon.transport.push(approval)
        #expect(await iterator.next()?.count == 1)
        daemon.transport.dropConnections()
        #expect(await iterator.next() == [])
        await #expect(throws: AgentError.self) { try await core.respond(to: id, with: .deny(message: "")) }
    }

    private func nativeAutoReviewed(_ daemon: Daemon) async throws -> CodexThreadCore {
        let core = CodexThreadCore(threadID: daemon.threadID, client: daemon.client, retryDelay: .milliseconds(10))
        let collected = Collected(core)
        #expect(await eventually { collected.hasHistory && collected.conversation.isComplete })
        daemon.transport.notify("thread/settings/updated", [
            "threadId": .string(daemon.threadID),
            "threadSettings": ["approvalPolicy": "on-request", "approvalsReviewer": "auto_review", "sandboxPolicy": ["type": "workspaceWrite"]],
        ])
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u1", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "u1" })
        return core
    }

    private func review(_ daemon: Daemon, _ status: String, action: JSONValue = ["type": "command", "command": "ls"]) {
        daemon.transport.notify("item/autoApprovalReview/completed", [
            "threadId": .string(daemon.threadID), "turnId": "u1", "reviewId": "r", "review": ["status": .string(status)], "action": action,
        ])
    }

    @Test func timedOutAutoReviewAsksTheUserUntilOneApprovalIsAnswered() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await nativeAutoReviewed(daemon)
        var requests = core.requests().makeAsyncIterator()
        #expect(await requests.next() == [])
        @Sendable func reviewers() -> [String?] { daemon.transport.requests("turn/settings/update").map { $0["approvalsReviewer"]?.stringValue } }
        review(daemon, "timedOut")
        #expect(await eventually { reviewers() == ["user"] })
        #expect(daemon.transport.requests("turn/settings/update").first?["turnId"] == "u1")
        daemon.transport.push([
            "id": 9, "method": "item/commandExecution/requestApproval",
            "params": ["threadId": .string(daemon.threadID), "turnId": "u1", "itemId": "c", "command": "ls"],
        ])
        let id = try #require(await requests.next()?.first?.id)
        _ = try await core.respond(to: id, with: .deny(message: ""))
        #expect(reviewers() == ["user", "auto_review"])
        // A later timeout of the same turn asks again.
        review(daemon, "timedOut")
        #expect(await eventually { reviewers() == ["user", "auto_review", "user"] })
    }

    @Test func timedOutMCPReviewAcceptsToolConsentAndRestoresReviewer() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await nativeAutoReviewed(daemon)
        var requests = core.requests().makeAsyncIterator()
        #expect(await requests.next() == [])
        review(daemon, "timedOut", action: ["type": "mcpToolCall", "server": "lab", "toolName": "demo"])
        #expect(await eventually { daemon.transport.requests("turn/settings/update").count == 1 })
        // Codex 0.180.0 with a local MCP server, substituting only thread and turn IDs.
        daemon.transport.push([
            "method": "mcpServer/elicitation/request", "id": 0,
            "params": [
                "threadId": .string(daemon.threadID), "turnId": "u1", "serverName": "lab", "environmentId": .null, "mode": "form",
                "_meta": [
                    "codex_approval_kind": "mcp_tool_call", "tool_name": "demo", "tool_description": "Test demo",
                    "tool_params": ["text": "approve me"], "tool_params_display": [["name": "text", "value": "approve me", "display_name": "text"]],
                ],
                "message": #"Allow the lab MCP server to run tool "demo"?"#, "requestedSchema": ["type": "object", "properties": [:]],
            ],
        ])
        let card = try #require(await requests.next()?.first)
        guard case let .approval(approval) = card.kind else { Issue.record("Missing approval"); return }
        #expect(approval.options.map(\.id) == ["accept", "cancel"])
        _ = try await core.respond(to: card.id, with: .choose(optionID: "accept"))
        #expect(daemon.transport.sent.contains { $0["id"] == 0 && $0["result"] == ["action": "accept"] })
        #expect(daemon.transport.requests("turn/settings/update").map { $0["approvalsReviewer"] } == ["user", "auto_review"])
        #expect(await requests.next() == [])
    }

    @Test func otherAutoReviewsKeepTheReviewer() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await nativeAutoReviewed(daemon)
        review(daemon, "approved")
        review(daemon, "denied")
        try await Task.sleep(for: .milliseconds(100))
        #expect(daemon.transport.requests("turn/settings/update").isEmpty)
        withExtendedLifetime(core) {}
    }

    @Test func reviewerChosenDuringTheTurnIsKept() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await nativeAutoReviewed(daemon)
        var requests = core.requests().makeAsyncIterator()
        #expect(await requests.next() == [])
        review(daemon, "timedOut")
        #expect(await eventually { daemon.transport.requests("turn/settings/update").count == 1 })
        daemon.transport.notify("thread/settings/updated", [
            "threadId": .string(daemon.threadID),
            "threadSettings": ["approvalPolicy": "on-request", "approvalsReviewer": "user", "sandboxPolicy": ["type": "workspaceWrite"]],
        ])
        daemon.transport.push([
            "id": 9, "method": "item/commandExecution/requestApproval",
            "params": ["threadId": .string(daemon.threadID), "turnId": "u1", "itemId": "c", "command": "ls"],
        ])
        let id = try #require(await requests.next()?.first?.id)
        _ = try await core.respond(to: id, with: .deny(message: ""))
        #expect(daemon.transport.requests("turn/settings/update").count == 1)
    }

    @Test func approveAllowsOneRetryOfTheChosenDenial() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let core = try await nativeAutoReviewed(daemon)
        var requests = core.requests().makeAsyncIterator()
        #expect(await requests.next() == [])
        #expect(!core.offerDenials())
        let collected = Collected(core)
        review(daemon, "timedOut", action: ["type": "command", "command": "pwd"])
        #expect(await eventually { collected.reported("review:r")?.command == "pwd" })
        review(daemon, "denied")
        #expect(await eventually { core.offerDenials() })
        let request = try #require(await requests.next()?.first)
        #expect(!request.blocksTurn)
        guard case let .questions(questions) = request.kind else { Issue.record("expected a question"); return }
        #expect(questions.first?.options.map(\.label) == ["ls"])
        await #expect(throws: AgentError.self) { try await core.respond(to: request.id, with: .answer(["denial": ["pwd"]])) }
        _ = try await core.respond(to: request.id, with: .answer(["denial": ["ls"]]))
        #expect(await requests.next() == [])
        #expect(await eventually { collected.reported("approved:r")?.command == "ls" })
        let sent = daemon.transport.requests("thread/approveGuardianDeniedAction")
        #expect(sent.count == 1)
        #expect(sent.first?["threadId"] == .string(daemon.threadID))
        #expect(sent.first?["event"]?["status"] == "denied")
        #expect(sent.first?["event"]?["turn_id"] == "u1")
        await #expect(throws: AgentError.self) { try await core.respond(to: request.id, with: .answer(["denial": ["ls"]])) }
        #expect(!core.offerDenials())
    }

    @Test func nativeAttachFailureEndsConversationAfterRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/resume", times: CodexThreadCore.retryLimit)
        let core = CodexThreadCore(threadID: daemon.threadID, client: daemon.client, retryDelay: .milliseconds(1))
        await #expect(throws: AgentError.self) {
            for try await update in core.conversation() {
                if case .reset(_, true) = update { break }
            }
        }
    }

    @Test func attachFailureShowsTheReasonAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/resume")
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.reported("problem:attach")?.text.contains("thread/resume broke") == true })
        #expect(await eventually { collected.hasHistory && collected.notice("problem:attach") == nil })
    }

    @Test func historyFailureShowsTheReasonAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/turns/list")
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.reported("problem:history")?.text.contains("thread/turns/list broke") == true })
        // The first of two pages already removes the notice.
        #expect(await eventually { collected.conversation.isComplete && collected.notice("problem:history") == nil })
        #expect(collected.hasHistory)
    }

    @Test func modelListFailureShowsAWarningAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("model/list")
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.reported("problem:models")?.kind == .warning })
        #expect(await eventually { daemon.transport.requests("model/list").count >= 2 && collected.notice("problem:models") == nil })
    }

    /// Without a ChatGPT account the daemon refuses `account/rateLimits/read` (verified live on 0.167.0): the account
    /// has no rate limits, which is no problem to show and nothing to retry.
    @Test func refusedRateLimitsShowNoProblemAndNoRetry() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("account/rateLimits/read", times: .max)
        let (_, collected) = try await attached(daemon)
        #expect(await eventually { daemon.transport.requests("account/rateLimits/read").count == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(daemon.transport.requests("account/rateLimits/read").count == 1)
        #expect(collected.notice("problem:limits") == nil)
    }

    @Test func retriesEndWhenTheClientStops() async throws {
        let daemon = try Daemon()
        daemon.failures.fail("model/list", times: .max)
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.notice("problem:models") != nil })
        daemon.client.stop()
        try await Task.sleep(for: .milliseconds(50))
        let failures = { daemon.logs.count { $0.contains("model list") } }
        let stopped = failures()
        try await Task.sleep(for: .milliseconds(200))
        #expect(failures() == stopped)
    }

    /// Attaches fully, so thread notifications reach the core.
    private func attached(_ daemon: Daemon) async throws -> (CodexThreadCore, Collected) {
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.hasHistory && collected.conversation.isComplete })
        return (core, collected)
    }

    @Test func nativeResumeFindsAlreadyRunningChildWithoutANotification() async throws {
        let daemon = try Daemon(extra: { method, _ in
            method == "thread/loaded/list" ? .result(["data": ["child"]]) : nil
        })
        defer { daemon.client.stop() }
        daemon.others.set("child", [
            "id": "child", "parentThreadId": .string(daemon.threadID),
            "status": ["type": "active", "activeFlags": ["waitingOnApproval"]],
        ])
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        let collected = Collected(core)
        #expect(await eventually {
            collected.conversation.isComplete && core.nativeActivity == SessionActivity(phase: .waitingForBackgroundAgents(1), awaitsUser: true)
        })
    }

    /// Q12 and Q13 replayed: Herdr reports the pane idle while a subagent turn runs after the root turn, and blocked
    /// while an async question is pending in a running turn. The core reports the phase from the threads instead.
    @Test func phaseFollowsRootAndSubagentThreads() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let fixture = try Fixture("subagent-spawn")
        let root = ThreadActivityTests.root, child = ThreadActivityTests.child
        let rewrite = { (value: JSONValue) throws -> JSONValue in
            try JSONValue.parse(Data(String(decoding: value.data(), as: UTF8.self)
                .replacingOccurrences(of: root, with: daemon.threadID).utf8))
        }
        daemon.others.set(child, try rewrite(try #require(fixture.result(of: "thread/read")?["thread"])))
        let notifications = try fixture.notifications.map { ($0.0, try rewrite($0.1)) }
        let (core, collected) = try await attached(daemon)
        let phase = Mutex<AgentPhase?>(nil)
        let statuses = core.status()
        let follow = Task { for await status in statuses { phase.withLock { $0 = status.phase } } }
        defer { follow.cancel() }
        #expect(await eventually { phase.withLock { $0 } == .idle })

        // Up to the child going active, before its turn starts: found by `thread/read`.
        let childActive = try #require(notifications.firstIndex {
            $0.0 == "thread/status/changed" && $0.1["threadId"]?.stringValue == child && $0.1["status"]?["type"] == "active"
        })
        for (method, params) in notifications[...childActive] { daemon.transport.notify(method, params) }
        #expect(await eventually { phase.withLock { $0 } == .waitingForBackgroundAgents(1) })
        #expect(daemon.transport.requests("thread/read").contains { $0["threadId"]?.stringValue == child })
        let herdrIdle = AgentPhase(agentWorking: false, conversation: collected.conversation, reported: phase.withLock { $0 })
        #expect(herdrIdle == .waitingForBackgroundAgents(1))

        for (method, params) in notifications[(childActive + 1)...] { daemon.transport.notify(method, params) }
        #expect(await eventually { phase.withLock { $0 } == .idle })
        #expect(await eventually { collected.conversation.items.last?.id.hasPrefix("turnEnd:") == true })
        #expect(collected.conversation.items.dropLast().last?.id.hasPrefix("subagent-completed-") == true)

        // An async question: Herdr reports blocked, the root thread stays active while the turn runs.
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": ["type": "active", "activeFlags": []]])
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "q1", "status": "inProgress", "rootTurnId": "q1"]])
        #expect(await eventually { phase.withLock { $0 } == .working })
        let herdrBlocked = AgentPhase(agentWorking: false, conversation: collected.conversation, reported: phase.withLock { $0 })
        #expect(herdrBlocked.isTurnRunning)
        let blocks = ConversationTurns.blocks(collected.conversation.items, isWorking: herdrBlocked.isTurnRunning)
        guard case let .work(work)? = blocks.last else { Issue.record("no work block last"); return }
        #expect(work.isRunning)

        // A reconnect forgets the turn whose end it may have missed; the phase comes from the next attach.
        daemon.transport.dropConnections()
        #expect(await eventually { phase.withLock { $0 } == .idle })
    }

    /// Q12 replayed: the subagent shows in the list with the nickname `thread/read` reports, its conversation streams
    /// from notifications of its thread while `thread/turns/list` holds no items yet, and Stop interrupts its turn.
    @Test func subagentConversationFollowsTheChildThread() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let fixture = try Fixture("subagent-spawn")
        let root = ThreadActivityTests.root, child = ThreadActivityTests.child
        let rewrite = { (value: JSONValue) throws -> JSONValue in
            try JSONValue.parse(Data(String(decoding: value.data(), as: UTF8.self)
                .replacingOccurrences(of: root, with: daemon.threadID).utf8))
        }
        daemon.others.set(child, try rewrite(try #require(fixture.result(of: "thread/read")?["thread"])))
        let notifications = try fixture.notifications.map { ($0.0, try rewrite($0.1)) }
        let (core, collected) = try await attached(daemon)
        let childStarted = try #require(notifications.firstIndex {
            $0.0 == "turn/started" && $0.1["threadId"]?.stringValue == child
        })
        for (method, params) in notifications[...childStarted] { daemon.transport.notify(method, params) }
        #expect(await eventually { collected.conversation.subagents.first?.agentType == "Faraday" })
        let subagent = try #require(collected.conversation.subagents.first)
        #expect(subagent.agentID == child)
        #expect(subagent.description == "worker_one")
        #expect(subagent.state == .running)

        #expect(await core.subagentSnapshot(subagent).0.isEmpty)
        #expect(daemon.transport.requests("thread/turns/list").contains { $0["threadId"]?.stringValue == child })

        let reply = try #require(notifications.firstIndex { $0.0 == "item/agentMessage/delta" && $0.1["threadId"]?.stringValue == child })
        for (method, params) in notifications[(childStarted + 1)...(reply + 2)] { daemon.transport.notify(method, params) }
        #expect(await eventually {
            await core.subagentSnapshot(subagent).0.contains { if case let .assistantText(text) = $0.content { text.hasPrefix("chunk0 chunk1") } else { false } }
        })
        #expect(collected.conversation.items.allSatisfy { $0.id != "msg_9" }, "child items stay out of the root conversation")

        #expect(try await core.interrupt(subagent: subagent).isEmpty)
        #expect(daemon.transport.requests("turn/interrupt") == [
            ["threadId": .string(child), "turnId": "01a27995-9432-7132-91d6-f41be156e607"],
        ])
        try await core.postInterrupt()()
        let posted = daemon.transport.requests("turn/interrupt").dropFirst().compactMap { $0["threadId"]?.stringValue }
        #expect(posted.last == child && posted.dropLast().allSatisfy { $0 == daemon.threadID })
        daemon.failures.fail("turn/interrupt", times: 2 * posted.count)
        let refused = try await core.postInterrupt()
        await #expect(throws: CodexServerError(code: -32603, message: "turn/interrupt broke")) { try await refused() }
        // An error for a turn that ended meanwhile is no failure.
        let late = try await core.postInterrupt()

        for (method, params) in notifications[(reply + 3)...] { daemon.transport.notify(method, params) }
        try await late()
        #expect(await eventually { collected.conversation.subagents.first?.state == .completed })
        #expect(await eventually { await core.subagentSnapshot(subagent).1.contextTokens == 1050 })
        let start = try #require(collected.conversation.items.first { $0.id == subagent.id }?.tool)
        #expect(start.status == .completed)
        #expect(collected.conversation.subagents.first?.durationMilliseconds == 7702)
        #expect(await core.subagentSnapshot(subagent).0.contains { $0.id == "msg_9" })
    }

    private final class TurnStatus: Sendable {
        private let value: Mutex<String?>
        init(_ value: String?) { self.value = Mutex(value) }
        var current: String? { value.withLock { $0 } }
        func set(_ newValue: String?) { value.withLock { $0 = newValue } }
    }

    /// Daemon whose root history holds one started subagent `c1` without an end, and whose newest turn of `c1` has
    /// `status` (none while nil).
    private func subagentDaemon(newestTurn status: TurnStatus) throws -> Daemon {
        let fixture = try #require(try Fixture("resume-paged").result(of: "thread/resume"))
        let root = try #require(fixture["thread"]?["id"]?.stringValue)
        let daemon = try Daemon { method, params in
            guard method == "thread/turns/list" else { return nil }
            if params["threadId"]?.stringValue == root {
                let start: JSONValue = [
                    "type": "subAgentActivity", "id": "s1", "kind": "started", "agentThreadId": "c1", "agentPath": "/root/score",
                    "startedAtMs": 1000,
                ]
                return .result(["data": [["id": "t1", "status": "completed", "items": [start]]], "nextCursor": .null])
            }
            let turns = status.current.map { [JSONValue.object(["id": "c1-turn", "status": .string($0), "items": []])] }
            return .result(["data": .array(turns ?? []), "nextCursor": .null])
        }
        daemon.others.set("c1", ["id": "c1", "agentNickname": "Ada", "status": ["type": "notLoaded"]])
        return daemon
    }

    private func attachedWithSubagent(_ daemon: Daemon) async throws -> (CodexThreadCore, Collected) {
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.conversation.isComplete && !collected.conversation.subagents.isEmpty })
        return (core, collected)
    }

    /// A daemon that stopped during the turn of a subagent records no end in the root thread (live, 0.179.0).
    @Test(arguments: [("interrupted", Subagent.State.stopped), ("completed", .completed), ("failed", .failed)])
    func subagentWithoutRecordedEndTakesTheEndOfItsNewestTurn(status: String, state: Subagent.State) async throws {
        let daemon = try subagentDaemon(newestTurn: TurnStatus(status))
        defer { daemon.client.stop() }
        let (core, collected) = try await attachedWithSubagent(daemon)
        #expect(await eventually { collected.conversation.subagents.first?.state == state })
        withExtendedLifetime(core) {}
    }

    @Test func stoppingASubagentWithoutRunningTurnEndsItsRow() async throws {
        let status = TurnStatus("inProgress")
        let daemon = try subagentDaemon(newestTurn: status)
        defer { daemon.client.stop() }
        let (core, collected) = try await attachedWithSubagent(daemon)
        #expect(await eventually { daemon.transport.requests("thread/turns/list").contains { $0["threadId"] == "c1" } })
        let subagent = try #require(collected.conversation.subagents.first)
        #expect(subagent.state == .running)

        status.set(nil)
        await #expect(throws: AgentError.self, "no turn to stop and no end to show") { try await core.interrupt(subagent: subagent) }

        status.set("interrupted")
        #expect(try await core.interrupt(subagent: subagent).isEmpty)
        #expect(await eventually { collected.conversation.subagents.first?.state == .stopped })
        #expect(daemon.transport.requests("turn/interrupt").isEmpty)
    }

    /// `turn/interrupt` leaves the commands of the subagent running (live, 0.179.0); only the given ones end.
    @Test func stoppingASubagentReturnsItsRunningCommands() async throws {
        let daemon = try subagentDaemon(newestTurn: TurnStatus("inProgress"))
        defer { daemon.client.stop() }
        let (core, collected) = try await attachedWithSubagent(daemon)
        let subagent = try #require(collected.conversation.subagents.first)
        daemon.terminals.set([
            ["itemId": "call_1", "processId": "41", "command": "just deploy", "cwd": "/w"],
            ["itemId": "call_2", "processId": "42", "command": "npm run dev", "cwd": "/w"],
        ])
        let shells = try await core.interrupt(subagent: subagent)
        #expect(shells.map(\.title) == ["just deploy", "npm run dev"])
        #expect(daemon.transport.requests("thread/backgroundTerminals/list").contains(["threadId": "c1"]))
        #expect(daemon.transport.requests("thread/backgroundTerminals/terminate").isEmpty)

        daemon.failures.fail("thread/backgroundTerminals/terminate")
        await #expect(throws: AgentError.self) { try await core.stopShells(shells, of: subagent) }
        #expect(daemon.transport.requests("thread/backgroundTerminals/terminate") == [
            ["threadId": "c1", "processId": "41"], ["threadId": "c1", "processId": "42"],
        ], "a failure leaves no other command running")
    }

    @Test func stoppingASubagentReportsAnUnreadableCommandList() async throws {
        let daemon = try subagentDaemon(newestTurn: TurnStatus("inProgress"))
        defer { daemon.client.stop() }
        let (core, collected) = try await attachedWithSubagent(daemon)
        let subagent = try #require(collected.conversation.subagents.first)
        daemon.failures.fail("thread/backgroundTerminals/list")
        await #expect(throws: AgentError.deliveredWithProblem(
            "Stopped the subagent, but couldn't check for running commands: thread/backgroundTerminals/list broke"
        )) { try await core.interrupt(subagent: subagent) }
        #expect(daemon.transport.requests("turn/interrupt") == [["threadId": "c1", "turnId": "c1-turn"]])
    }

    @Test func reconnectReadsTheEndOfARunningSubagent() async throws {
        let status = TurnStatus("inProgress")
        let daemon = try subagentDaemon(newestTurn: status)
        defer { daemon.client.stop() }
        let (core, collected) = try await attachedWithSubagent(daemon)
        #expect(await eventually { daemon.transport.requests("thread/turns/list").contains { $0["threadId"] == "c1" } })
        #expect(collected.conversation.subagents.first?.state == .running)
        status.set("interrupted")
        daemon.transport.dropConnections()
        #expect(await eventually { collected.conversation.subagents.first?.state == .stopped })
        withExtendedLifetime(core) {}
    }

    @Test func interruptTargetsTheActiveTurn() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.interrupt()
        #expect(daemon.transport.requests("turn/interrupt").isEmpty, "no turn runs")
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u7", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "u7" })
        try await core.interrupt()
        #expect(daemon.transport.requests("turn/interrupt") == [["threadId": .string(daemon.threadID), "turnId": "u7"]])
    }

    @Test func liveTurnWinsOverDelayedIdleRefresh() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        let thread = JSONValue.string(daemon.threadID)
        daemon.transport.setHandler { method, _ in method == "thread/read" ? nil : .result([:]) }
        await #expect(throws: AgentError.self) { try await core.refreshStatus(timeout: .milliseconds(10)) }
        let count = daemon.transport.requests("thread/read").count
        let refresh = Task { try await core.refreshStatus() }
        #expect(await eventually { daemon.transport.requests("thread/read").count > count })
        let request = try #require(daemon.transport.sent.last { $0["method"] == "thread/read" }?["id"])
        daemon.transport.notify("turn/started", ["threadId": thread, "turn": ["id": "new", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "new" })
        daemon.transport.push(["id": request, "result": ["thread": ["id": thread, "status": ["type": "idle"]]]])
        await #expect(throws: AgentError.self) { try await refresh.value }
        #expect(core.activeTurnID == "new")
    }

    @Test func refreshPreservesAnActiveCodexTurn() async throws {
        let daemon = try Daemon(extra: { method, params in
            guard method == "thread/read", let id = params["threadId"] else { return nil }
            return .result(["thread": ["id": id, "status": ["type": "active", "activeFlags": []]]])
        })
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        let thread = JSONValue.string(daemon.threadID)
        daemon.transport.notify("turn/started", ["threadId": thread, "turn": ["id": "u", "status": "inProgress"]])
        daemon.transport.notify("item/started", [
            "threadId": thread, "turnId": "u", "item": ["type": "contextCompaction", "id": "k"],
        ])
        #expect(await eventually { collected.conversation.compacting != nil })
        await #expect(throws: AgentError.self) { try await core.refreshStatus() }
        #expect(core.activeTurnID == "u")
        #expect(collected.conversation.compacting != nil)
    }

    @Test func refreshReconcilesStaleCompactionWithoutInterruptingOrReloading() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        let thread = JSONValue.string(daemon.threadID)
        let resumes = daemon.transport.requests("thread/resume").count
        daemon.transport.notify("turn/started", ["threadId": thread, "turn": ["id": "u", "status": "inProgress"]])
        daemon.transport.notify("item/started", [
            "threadId": thread, "turnId": "u", "item": ["type": "contextCompaction", "id": "k"],
        ])
        #expect(await eventually { collected.conversation.compacting != nil })
        daemon.failures.fail("thread/read")
        await #expect(throws: (any Error).self) { try await core.refreshStatus() }
        #expect(core.activeTurnID == "u")
        #expect(collected.conversation.compacting != nil)
        try await core.refreshStatus()
        #expect(await eventually { collected.conversation.compacting == nil })
        #expect(core.activeTurnID == nil)
        #expect(core.nativeActivity?.phase == .idle)
        #expect(daemon.transport.requests("turn/interrupt").isEmpty)
        #expect(daemon.transport.requests("thread/resume").count == resumes)
    }

    @Test func rewindRevertsBeforeTheTurnOfThePromptAndAttachesAgain() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        let page = try #require(try Fixture("resume-paged").result(of: "thread/turns/list")).decode(WirePage<WireTurn>.self)
        let turn = try #require(page.data.first { ($0.items ?? []).contains { $0.isUserMessage } })
        let prompt = try #require(turn.items?.first { $0.isUserMessage })
        #expect(collected.conversation.items.contains { $0.id == prompt.id })
        try await core.rewind(beforePrompt: prompt.id)
        #expect(daemon.transport.requests("thread/revert") == [["threadId": .string(daemon.threadID), "beforeTurnId": .string(turn.id)]])
        await #expect(throws: AgentError.self) { try await core.rewind(beforePrompt: "unknown") }
        let pages = daemon.transport.requests("thread/turns/list").count
        let resumes = daemon.transport.requests("thread/resume").count
        daemon.transport.notify("thread/reverted", ["threadId": .string(daemon.threadID)])
        #expect(await eventually { daemon.transport.requests("thread/turns/list").count >= pages + 2 })
        // The daemon reloads a reverted thread, which ends the subscription; the core resumes it again.
        #expect(daemon.transport.requests("thread/resume").count == resumes + 1)
    }

    /// Q12 Background Terminals: a command outliving its turn is a shell; stop terminates its process, the failed
    /// completion shows it stopped, and the item keeps its place in the ended turn.
    @Test func backgroundShellRunsPastItsTurnAndStops() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        #expect(await eventually { daemon.transport.requests("thread/backgroundTerminals/list").count == 1 }, "read after the history")
        let thread = JSONValue.string(daemon.threadID)
        let command: JSONValue = [
            "type": "commandExecution", "id": "call_9", "command": "/bin/zsh -lc 'npm run dev'", "cwd": "/w",
            "processId": "4242", "source": "unifiedExecStartup", "status": "inProgress",
            "commandActions": [["type": "unknown", "command": "npm run dev"]], "startedAtMs": 1_797_336_070_800,
        ]
        daemon.transport.notify("turn/started", ["threadId": thread, "turn": ["id": "u9", "status": "inProgress"]])
        daemon.transport.notify("item/started", ["threadId": thread, "turnId": "u9", "item": command])
        #expect(await eventually { collected.conversation.items.contains { $0.id == "call_9" } })
        #expect(collected.conversation.backgroundShells.isEmpty, "a command inside its turn is a running tool")
        daemon.transport.notify("turn/completed", ["threadId": thread, "turn": ["id": "u9", "status": "completed"]])
        #expect(await eventually { collected.conversation.backgroundShells.map(\.state) == [.running] })
        let shell = try #require(collected.conversation.backgroundShells.first)
        #expect(shell.id == "call_9" && shell.taskID == "4242" && shell.title == "npm run dev" && shell.started != nil)

        daemon.terminals.set([["itemId": "call_9", "processId": "4242", "command": "npm run dev", "cwd": "/w"]])
        try await core.stopBackgroundShell("call_9")
        #expect(daemon.transport.requests("thread/backgroundTerminals/terminate") == [["threadId": thread, "processId": "4242"]])
        guard case var .object(failed) = command else { return }
        failed["status"] = "failed"
        failed["exitCode"] = -1
        daemon.transport.notify("item/completed", ["threadId": thread, "turnId": "u9", "item": .object(failed)])
        #expect(await eventually { collected.conversation.backgroundShells.map(\.state) == [.stopped] })
        let ids = collected.conversation.items.map(\.id)
        #expect(ids.firstIndex(of: "call_9")! < ids.firstIndex(of: "turnEnd:u9")!)
    }

    /// A shell running before the attach shows from the daemon list, its command item in an ended turn although
    /// history omits it; Stop All closes every process of the thread.
    @Test func listedShellShowsAfterAttachAndStopAllClosesIt() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.terminals.set([["itemId": "call_1", "processId": "77", "command": "npm run dev", "cwd": "/w"]])
        let (core, collected) = try await attached(daemon)
        #expect(await eventually { collected.conversation.backgroundShells.map(\.title) == ["npm run dev"] })
        let ids = collected.conversation.items.map(\.id)
        let placed = try #require(ids.firstIndex(of: "call_1"))
        #expect(ids[(placed + 1)...].contains { $0.hasPrefix("turnEnd:") }, "inside an ended turn")
        try await core.stopBackgroundShells()
        #expect(daemon.transport.requests("thread/backgroundTerminals/clean") == [["threadId": .string(daemon.threadID)]])
        // The daemon completes each closed process failed with exit code 143 (Q12).
        daemon.transport.notify("item/completed", [
            "threadId": .string(daemon.threadID), "turnId": "unknown-turn",
            "item": [
                "type": "commandExecution", "id": "call_1", "command": "npm run dev", "cwd": "/w", "processId": "77",
                "status": "failed", "exitCode": 143, "commandActions": [],
            ],
        ])
        #expect(await eventually { collected.conversation.backgroundShells.map(\.state) == [.stopped] })
    }

    @Test func renameTargetsAttachedThreadAndFollowsProviderTitles() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        let thread = JSONValue.string(daemon.threadID)
        try await core.rename(to: "Fix tests")
        #expect(daemon.transport.requests("thread/name/set") == [["threadId": thread, "name": "Fix tests"]])
        daemon.transport.notify("thread/name/updated", ["threadId": thread, "threadName": "Revised title"])
        #expect(await eventually { collected.conversation.title == "Revised title" })
        daemon.failures.fail("thread/name/set")
        await #expect(throws: AgentError.self) { try await core.rename(to: "Rejected") }
        #expect(collected.conversation.title == "Revised title")
    }

    @Test func shellCommandUsesNativeThreadAndChecksDirectory() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        let directory = try #require(core.settingsContext.directory)
        let command = "printf 'abc' | tr a-z A-Z"
        await #expect(throws: AgentError.self) { try await core.runShellCommand(command, directory: directory + "/other") }
        try await core.runShellCommand(command, directory: directory)
        #expect(daemon.transport.requests("thread/shellCommand") == [
            ["threadId": .string(daemon.threadID), "command": .string(command)]
        ])
        #expect(daemon.transport.requests("turn/start").isEmpty)
    }

    @Test func compactStartsCompaction() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.compact()
        #expect(daemon.transport.requests("thread/compact/start") == [["threadId": .string(daemon.threadID)]])
    }

    @Test func approvalAndQuestionsAreAnsweredWithTheChoice() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        var requests = core.requests().makeAsyncIterator()
        _ = await requests.next()
        daemon.transport.push([
            "id": 11, "method": "item/commandExecution/requestApproval",
            "params": ["threadId": .string(daemon.threadID), "turnId": "u1", "itemId": "c", "command": "ls"],
        ])
        let approval = try #require(await requests.next()?.first)
        guard case let .approval(details) = approval.kind, let allow = details.options.first(where: { $0.role == .allowOnce }) else {
            Issue.record("expected approval"); return
        }
        #expect(try await core.respond(to: approval.id, with: .choose(optionID: allow.id)) == .accepted)
        #expect(daemon.transport.sent.contains { $0["id"] == 11 && $0["result"]?["decision"] == "accept" })
        _ = await requests.next()
        daemon.transport.push([
            "id": 12, "method": "item/tool/requestUserInput",
            "params": [
                "threadId": .string(daemon.threadID), "turnId": "u1", "itemId": "q", "isBlocking": true,
                "questions": [["id": "color", "header": "Color", "question": "Which?", "options": [["label": "red"]]]],
            ],
        ])
        let question = try #require(await requests.next()?.first)
        #expect(try await core.respond(to: question.id, with: .answer(["color": ["red"]])) == .accepted)
        #expect(daemon.transport.sent.contains { $0["id"] == 12 && $0["result"]?["answers"]?["color"]?["answers"] == ["red"] })
    }

    @Test func asyncQuestionIsAnsweredWithTheReplyEnvelope() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        var requests = core.requests().makeAsyncIterator()
        _ = await requests.next()
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u9", "status": "inProgress"]])
        daemon.transport.notify("item/completed", [
            "threadId": .string(daemon.threadID), "turnId": "u9",
            "item": [
                "type": "agentMessage", "id": "call_5", "text": "Which env?", "delivery": "async",
                "questions": [["title": "Which env?", "options": ["Staging", "Prod"]], ["title": "Why?", "options": nil]],
            ],
        ])
        let request = try #require(await requests.next()?.first)
        #expect(request.showsItem)
        guard case let .questions(questions) = request.kind else { Issue.record("not questions"); return }
        #expect(await eventually { core.activeTurnID == "u9" })
        #expect(try await core.respond(to: request.id, with: .answer([questions[0].id: ["Prod"]])) == .accepted)
        let steer = try #require(daemon.transport.requests("turn/steer").first)
        #expect(steer["expectedTurnId"] == "u9")
        let text = try #require(steer["input"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(AsyncQuestions.replies(in: text) == [QuestionReply(questionID: questions[0].id, question: "Which env?", answer: "Prod")])
        guard case let .questions(remaining)? = await requests.next()?.first?.kind else { Issue.record("no request left"); return }
        #expect(remaining.map(\.id) == [questions[1].id], "the answered question leaves before the reply arrives")

        daemon.transport.notify("turn/completed", ["threadId": .string(daemon.threadID), "turn": ["id": "u9", "status": "completed"]])
        #expect(await eventually { core.activeTurnID == nil })
        #expect(try await core.respond(to: request.id, with: .answer([questions[1].id: ["because"]])) == .accepted)
        #expect(daemon.transport.requests("turn/start").count == 1, "a question outlives its turn and starts a new one")
        let last = await requests.next()
        #expect(last == [], "\(String(describing: last))")
    }

    @Test func dismissedAsyncQuestionLeavesWithoutAMessage() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        var requests = core.requests().makeAsyncIterator()
        _ = await requests.next()
        daemon.transport.notify("item/completed", [
            "threadId": .string(daemon.threadID), "turnId": "u9",
            "item": ["type": "agentMessage", "id": "call_6", "text": "Q?", "delivery": "async", "questions": [["title": "Q?"]]],
        ])
        let request = try #require(await requests.next()?.first)
        #expect(try await core.respond(to: request.id, with: .deny(message: "")) == .accepted)
        #expect(await requests.next() == [])
        #expect(daemon.transport.requests("turn/start").isEmpty && daemon.transport.requests("turn/steer").isEmpty)
    }

    /// A failed `thread/read` of a subagent thread is retried: its card gets nickname and role.
    @Test func subagentThreadReadIsRetried() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let fixture = try Fixture("subagent-spawn")
        let root = ThreadActivityTests.root, child = ThreadActivityTests.child
        let rewrite = { (value: JSONValue) throws -> JSONValue in
            try JSONValue.parse(Data(String(decoding: value.data(), as: UTF8.self)
                .replacingOccurrences(of: root, with: daemon.threadID).utf8))
        }
        daemon.others.set(child, try rewrite(try #require(fixture.result(of: "thread/read")?["thread"])))
        let (core, collected) = try await attached(daemon)
        // Enough failures for the first read of the activity lookup and of the subagent info each.
        daemon.failures.fail("thread/read", times: 3)
        for (method, params) in try fixture.notifications.map({ ($0.0, try rewrite($0.1)) }) {
            daemon.transport.notify(method, params)
        }
        #expect(await eventually { collected.conversation.subagents.first?.agentType == "Faraday" })
        #expect(daemon.logs.count { $0.contains("thread/read broke") } == 3)
        withExtendedLifetime(core) {}
    }

    /// A failed `thread/backgroundTerminals/list` after the history is retried.
    @Test func backgroundTerminalListIsRetried() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.terminals.set([["itemId": "call_1", "processId": "77", "command": "npm run dev", "cwd": "/w"]])
        daemon.failures.fail("thread/backgroundTerminals/list", times: 2)
        let (core, collected) = try await attached(daemon)
        #expect(await eventually { collected.conversation.backgroundShells.map(\.title) == ["npm run dev"] })
        #expect(daemon.transport.requests("thread/backgroundTerminals/list").count == 3)
        withExtendedLifetime(core) {}
    }

    /// The history of a subagent thread is retried `retryLimit` times; the notice then stays without "Retrying".
    @Test func subagentHistoryRetriesEnd() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let started = #"{"type":"subAgentActivity","id":"s1","kind":"started","agentThreadId":"c9","agentPath":"/root/a","startedAtMs":1000}"#
        let (core, collected) = try await attached(daemon)
        daemon.transport.notify("item/completed", [
            "threadId": .string(daemon.threadID), "turnId": "t1", "item": try JSONValue.parse(Data(started.utf8)),
        ])
        #expect(await eventually { collected.conversation.subagents.first?.agentID == "c9" })
        let subagent = try #require(collected.conversation.subagents.first)
        daemon.failures.fail("thread/turns/list", times: .max)
        let items = await core.subagentSnapshot(subagent).0
        let pages = { @Sendable in
            daemon.transport.requests("thread/turns/list").filter {
                $0["threadId"] == "c9" && $0["limit"] == .int(CodexThreadCore.historyPageSize)
            }.count
        }
        #expect(pages() == CodexThreadCore.retryLimit)
        guard case let .notice(notice)? = items.first(where: { $0.id == "problem:history" })?.content else {
            Issue.record("no notice"); return
        }
        #expect(!notice.text.contains("Retrying"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(pages() == CodexThreadCore.retryLimit)
    }

    /// An activity notification that does not decode is logged and shown, not dropped.
    @Test func undecodableActivityEventIsLogged() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": "broken"])
        #expect(await eventually { daemon.logs.count { $0.contains("cannot read thread/status/changed") } == 1 })
        #expect(await eventually { collected.notice("decode:thread/status/changed") != nil })
        withExtendedLifetime(core) {}
    }

    /// Codex keeps the question open, so only the app remembers the dismissal: a later core of the thread (after
    /// the chat feed expired, or after a restart with the same file) hides it too.
    @Test func dismissedAsyncQuestionStaysDismissedForLaterCores() async throws {
        let question: JSONValue = ["type": "agentMessage", "id": "call_6", "text": "Q?", "delivery": "async", "questions": [["title": "Q?"]]]
        let daemon = try Daemon(extra: { method, params in
            method == "thread/turns/list" && params["cursor"] == nil
                ? .result(["data": [["id": "u9", "status": "completed", "items": [question]]], "nextCursor": .null])
                : nil
        })
        defer { daemon.client.stop() }
        let file = FileManager.default.temporaryDirectory.appending(path: "codex-dismissed-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        /// A new core of the thread and its requests, once its history loaded.
        func open(_ dismissalsURL: URL?) async throws -> (CodexThreadCore, [AgentRequest]) {
            let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID, dismissalsURL: dismissalsURL)
            let collected = Collected(core)
            #expect(await eventually { collected.conversation.isComplete })
            var requests = core.requests().makeAsyncIterator()
            return (core, try #require(await requests.next()))
        }

        let (first, shown) = try await open(file)
        #expect(shown.count == 1)
        let request = try #require(shown.first)
        #expect(try await first.respond(to: request.id, with: .deny(message: "")) == .accepted)
        #expect(try await open(file).1 == [], "a new core with the stored dismissals")
        #expect(try await open(nil).1.count == 1, "without the store the question shows again")
    }

    @Test func reconnectAttachesAgain() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        #expect(daemon.transport.requests("thread/resume").count == 1)
        daemon.transport.dropConnections()
        #expect(await eventually { daemon.transport.requests("thread/resume").count == 2 })
        #expect(await eventually { collected.hasHistory && collected.conversation.isComplete })
        withExtendedLifetime(core) {}
    }
}

/// Slash commands typed into a Codex chat (`CodexThreadCore.submitNative`).
@Suite struct CodexSlashCommandTests {
    private static let skills: JSONValue = [
        "data": [["cwd": "/p", "skills": [
            ["name": "imagegen", "path": "/s/imagegen/SKILL.md", "scope": "system", "enabled": true],
            ["name": "lint", "path": "/s/lint/SKILL.md", "scope": "repo"],
            ["name": "compact", "path": "/s/compact/SKILL.md"],
            ["name": "off", "path": "/s/off/SKILL.md", "enabled": false],
        ]]],
    ]

    /// A core of the fixture thread with its history loaded: an attach that ends after a command reloads the thread, which
    /// drops app-only items.
    private func attached(_ daemon: Daemon) async throws -> (CodexThreadCore, Collected) {
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.conversation.isComplete })
        return (core, collected)
    }

    private func commandItems(_ collected: Collected) -> [ConversationItem.Content] {
        collected.conversation.items.filter { $0.id.hasPrefix("command:") }.map(\.content)
    }

    @Test func reviewWithInstructionsStartsAReviewNotATurn() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        try await core.submitNative(PromptSubmission(text: "/review focus on auth"), immediately: false)
        let review = try #require(daemon.transport.requests("review/start").first)
        #expect(review["target"] == ["type": "custom", "instructions": "focus on auth"])
        #expect(daemon.transport.requests("turn/start").isEmpty)
        #expect(await eventually { commandItems(collected) == [.slashCommand(SlashCommand("review", arguments: "focus on auth"))] })
    }

    @Test func mcpShowsTheServersAsCommandOutput() async throws {
        let daemon = try Daemon(extra: { method, _ in
            method == "mcpServerStatus/list"
                ? .result(["data": [["name": "docs", "runtimeStatus": "connected", "authStatus": "unsupported", "tools": [:]]], "nextCursor": .null])
                : nil
        })
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        try await core.submitNative(PromptSubmission(text: "/mcp"), immediately: false)
        #expect(daemon.transport.requests("mcpServerStatus/list").first?["detail"] == "toolsAndAuthOnly")
        #expect(await eventually {
            commandItems(collected).contains { if case let .commandOutput(text) = $0 { text.plain.contains("• docs") } else { false } }
        })
    }

    @Test func failedCommandLeavesNoRecord() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "thread/name/set" ? .error(code: -32600, message: "nope") : nil })
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        await #expect(throws: AgentError.rejected("nope")) { try await core.submitNative(PromptSubmission(text: "/rename x"), immediately: false) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await eventually { commandItems(collected).isEmpty })
    }

    @Test func skillStartsATurnWithTheSkillItem() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        let names = await core.nativeCommands().map(\.name)
        #expect(names.contains("imagegen") && names.contains("compact"))
        #expect(daemon.transport.requests("skills/list").first?["cwds"] == ["/private/tmp/cxlab/work"])
        try await core.submitNative(PromptSubmission(text: "/imagegen a cat"), immediately: false)
        let input = try #require(daemon.transport.requests("turn/start").first?["input"]?.arrayValue)
        #expect(input.map { $0["type"]?.stringValue } == ["text", "skill"])
        #expect(input[0]["text"] == "$imagegen a cat")
        #expect(input[1] == ["type": "skill", "name": "imagegen", "path": "/s/imagegen/SKILL.md"])
        #expect(CodexThreadCore.normalizedPromptText("$imagegen  a cat") == CodexThreadCore.normalizedPromptText("/imagegen a cat"))
    }

    @Test func inlineSkillsSendExplicitItemsAndPreserveAttachments() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        let text = "please /lint, then\n/imagegen… and /lint again. Keep /compact /off /unknown /lint/file /lint.swift src/lint"
        let sent = "please $lint, then\n$imagegen… and $lint again. Keep /compact /off /unknown /lint/file /lint.swift src/lint"
        try await core.submitNative(.init(text: text, files: [URL(filePath: "/tmp/notes.txt")]), immediately: false)
        let request = try #require(daemon.transport.requests("turn/start").first)
        #expect(request["input"] == [
            ["type": "text", "text": .string(sent + "\n/tmp/notes.txt"), "text_elements": []],
            ["type": "skill", "name": "lint", "path": "/s/lint/SKILL.md"],
            ["type": "skill", "name": "imagegen", "path": "/s/imagegen/SKILL.md"],
        ])
        #expect(CodexThreadCore.normalizedPromptText(sent) == CodexThreadCore.normalizedPromptText(text))
    }

    @Test func recalledServerQueueRestoresOnlyExplicitSkills() async throws {
        let entry: JSONValue = ["id": "q", "input": [
            ["type": "text", "text": "inspect $HOME with $lint…"],
            ["type": "skill", "name": "lint", "path": "/s/lint/SKILL.md"],
        ]]
        let draft = ItemMapper.queuedPrompt(try entry.decode(WireQueuedSubmission.self)).text
        #expect(draft == "inspect $HOME with /lint…")
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.submitNative(.init(text: draft), immediately: false)
        let input = try #require(daemon.transport.requests("turn/start").first?["input"]?.arrayValue)
        #expect(input.last?["path"] == "/s/lint/SKILL.md")
    }

    @Test func queuedLeadingSkillIncludesInlineSkills() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u4", "status": "inProgress"]])
        try #require(await eventually { core.activeTurnID == "u4" })
        try await core.submitNative(.init(text: "/imagegen a cat then /lint"), immediately: false)
        let input = try #require(daemon.transport.requests("thread/queue/add").first?["input"]?.arrayValue)
        #expect(input.first?["text"] == "$imagegen a cat then $lint")
        #expect(input.compactMap { $0["name"]?.stringValue } == ["imagegen", "lint"])
    }

    @Test func skillSteersWithOriginalClientID() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "u4", "status": "inProgress"]])
        try #require(await eventually { core.activeTurnID == "u4" })
        var submission = PromptSubmission(text: "/imagegen a cat", clientID: "skill")
        submission.delivery = .steer
        try await core.submitNative(submission, immediately: false)
        let steer = try #require(daemon.transport.requests("turn/steer").first)
        #expect(steer["clientUserMessageId"] == "skill")
        #expect(steer["input"]?.arrayValue?.last?["type"] == "skill")
    }

    /// A failed `skills/list` is no empty skill list: the command fails with the reason, and the next use reads again.
    @Test func failedSkillListFailsTheCommandAndRetries() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        daemon.failures.fail("skills/list", times: 2)
        let (core, _) = try await attached(daemon)
        await #expect(throws: AgentError.rejected(
            "Couldn't read the Codex skills (skills/list broke), so /imagegen can't be checked as a skill. Send it again to retry."
        )) { try await core.submitNative(PromptSubmission(text: "/imagegen a cat"), immediately: false) }
        await #expect(throws: AgentError.rejected("skills/list broke")) { try await core.submitNative(PromptSubmission(text: "/skills"), immediately: false) }
        #expect(daemon.transport.requests("turn/start").isEmpty)
        #expect(daemon.logs.count { $0.contains("skills") && $0.contains("skills/list broke") } == 2)
        try await core.submitNative(PromptSubmission(text: "/imagegen a cat"), immediately: false)
        #expect(daemon.transport.requests("turn/start").first?["input"]?.arrayValue?.first?["text"] == "$imagegen a cat")
    }

    @Test func unknownSlashTextIsAPrompt() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, _) = try await attached(daemon)
        try await core.submitNative(PromptSubmission(text: "/Users/me/notes.md summarize"), immediately: false)
        #expect(daemon.transport.requests("turn/start").first?["input"]?.arrayValue?.first?["text"] == "/Users/me/notes.md summarize")
    }

    @Test func commandOnlyTheTUIRunsIsRefused() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let (core, collected) = try await attached(daemon)
        await #expect(throws: AgentError.self) { try await core.submitNative(PromptSubmission(text: "/new"), immediately: false) }
        #expect(daemon.transport.requests("turn/start").isEmpty)
        #expect(commandItems(collected).isEmpty)
    }
}
