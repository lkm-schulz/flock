import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Synchronization
import TestSupport
import Testing

/// Daemon double answering from the `resume-paged` fixture for one thread, loaded while `loaded` is set.
private struct Daemon {
    final class Flag: Sendable {
        private let value: Mutex<Bool>
        init(_ value: Bool) { self.value = Mutex(value) }
        var isSet: Bool { value.withLock { $0 } }
        func set(_ newValue: Bool) { value.withLock { $0 = newValue } }
    }

    let transport: FakeCodexTransport
    let client: CodexClient
    let threadID: String
    let thread: JSONValue
    let loaded: Flag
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
    init(loaded: Bool = true, missingRolloutReplies: Int = 0, extra: FakeCodexTransport.Handler? = nil) throws {
        let fixture = try Fixture("resume-paged")
        let resume = try #require(fixture.result(of: "thread/resume"))
        let turns = try #require(fixture.result(of: "thread/turns/list"))
        let thread = try #require(resume["thread"]?["id"]?.stringValue)
        threadID = thread
        self.thread = resume["thread"] ?? .null
        let isLoaded = Flag(loaded)
        self.loaded = isLoaded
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
            case "thread/loaded/list": return .result(["data": isLoaded.isSet ? [.string(thread)] : []])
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

    func core(lineage: CodexThreadLineage? = nil, unloaded: @escaping @Sendable (String) -> Void = { _ in }) -> CodexThreadCore {
        CodexThreadCore(threadID: threadID, client: client, lineage: lineage, retryDelay: .milliseconds(10), unloaded: unloaded)
    }
}

private extension WireItem {
    var isUserMessage: Bool { if case .userMessage = body { true } else { false } }
}

/// A `CODEX_HOME` with the `rollout-embedded` fixture recorded for each thread, its `session_meta.source` set to the
/// given source (`cli` for a TUI with an embedded app-server, `vscode` for a TUI attached to the daemon).
private struct RolloutHome {
    let url = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")

    init(_ threads: [String: String] = [:]) throws {
        try FileManager.default.createDirectory(at: url.appending(path: "sessions/2026/12/04"), withIntermediateDirectories: true)
        for (thread, source) in threads { try record(thread, source: source) }
    }

    /// Records `thread`; with `openTurn`, the rollout ends before the `task_complete` line, as after a daemon that
    /// stopped during the turn.
    func record(_ thread: String, source: String, openTurn: Bool = false) throws {
        var lines = Self.fixtureLines.map { $0.replacingOccurrences(of: #""source": "cli""#, with: #""source": "\#(source)""#) }
        if openTurn { lines.removeAll { $0.contains(#""task_complete""#) } }
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file(thread))
    }

    /// Appends the `task_complete` line of the fixture to the rollout of `thread`.
    func completeTurn(_ thread: String) throws {
        let handle = try FileHandle(forWritingTo: file(thread))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((Self.fixtureLines.first { $0.contains(#""task_complete""#) }! + "\n").utf8))
    }

    private func file(_ thread: String) -> URL {
        url.appending(path: "sessions/2026/12/04/rollout-2026-12-04T10-03-50-\(thread).jsonl")
    }

    private static var fixtureLines: [String] {
        String(decoding: (try? Fixture.data("rollout-embedded", extension: "jsonl")) ?? Data(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private func isComplete(_ update: ConversationUpdate) -> Bool {
    if case .reset(_, true) = update { true } else { false }
}

/// Collects the conversation of `core` into one `Conversation` in the background.
private final class Collected: Sendable {
    private final class Box: Sendable { let value = Mutex(Conversation()) }
    private let box = Box()
    private let task: Task<Void, Never>

    init(_ core: CodexThreadCore) {
        let stream = core.conversation()
        let box = box
        task = Task {
            do { for try await update in stream { box.value.withLock { $0.apply(update) } } } catch {}
        }
    }

    deinit { task.cancel() }

    var conversation: Conversation { box.value.withLock { $0 } }

    func notice(_ id: String) -> Notice? {
        conversation.items.first { $0.id == id }.flatMap { if case let .notice(notice) = $0.content { notice } else { nil } }
    }

    var hasHistory: Bool { conversation.items.contains { if case .userPrompt = $0.content { true } else { false } } }
}

/// Collects the conversation of `session` into one `Conversation` in the background.
private final class SessionConversation: Sendable {
    private final class Box: Sendable { let value = Mutex(Conversation()) }
    private let box = Box()
    private let task: Task<Void, Never>

    init(_ session: any AgentSession) {
        let stream = session.conversation()
        let box = box
        task = Task {
            do { for try await update in stream { box.value.withLock { $0.apply(update) } } } catch {}
        }
    }

    deinit { task.cancel() }

    var conversation: Conversation { box.value.withLock { $0 } }
}

/// Collects the latest requests of a session in the background.
private final class SessionRequests: Sendable {
    private final class Box: Sendable { let value = Mutex<[AgentRequest]?>(nil) }
    private let box = Box()
    private let task: Task<Void, Never>

    init(_ session: any AgentSession) {
        let stream = session.requests()
        let box = box
        task = Task { for await requests in stream { box.value.withLock { $0 = requests } } }
    }

    deinit { task.cancel() }

    var latest: [AgentRequest]? { box.value.withLock { $0 } }
}

@Suite struct CodexThreadCoreTests {
    /// Resuming a thread the daemon does not hold would make the app a second writer next to its embedded TUI.
    @Test func threadOutsideTheDaemonIsReportedNotResumed() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let reported = Mutex<[String]>([])
        let core = daemon.core { id in reported.withLock { $0.append(id) } }
        let stream = core.conversation()
        #expect(await eventually { reported.withLock { $0 } == [daemon.threadID] })
        #expect(daemon.transport.requests("thread/resume").isEmpty)
        withExtendedLifetime(stream) {}
    }

    /// A daemon restart drops the connection, and the new daemon holds the thread only once its TUI reconnects
    /// (`thread/started`). The core attaches again then, without an app restart, and never resumes the thread before.
    @Test func coreAttachesAgainWhenADaemonRestartLoadsTheThreadLater() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let reported = Mutex<[String]>([])
        let core = daemon.core { id in reported.withLock { $0.append(id) } }
        let collected = Collected(core)
        #expect(await eventually { collected.hasHistory })
        let resumes = daemon.transport.requests("thread/resume").count
        daemon.loaded.set(false)
        daemon.transport.dropConnections()
        #expect(await eventually { reported.withLock { $0 } == [daemon.threadID] })
        try await Task.sleep(for: .milliseconds(50))
        #expect(daemon.transport.requests("thread/resume").count == resumes)
        daemon.loaded.set(true)
        daemon.transport.notify("thread/started", ["thread": daemon.thread])
        #expect(await eventually { daemon.transport.requests("thread/resume").count == resumes + 1 })
        #expect(await eventually { collected.hasHistory })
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
        daemon.transport.setHandler { method, _ in
            switch method {
            case "thread/resume": .result(["thread": thread, "model": "other-model"])
            case "thread/loaded/list": nil
            default: .result(["data": []])
            }
        }
        daemon.transport.dropConnections()
        try #require(await eventually { !daemon.transport.requests("thread/loaded/list").isEmpty })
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

    @Test func nativeStatusUsesRunningShellWhenHistoryOmitsCommand() async throws {
        let daemon = try Daemon { method, _ in
            guard method == "thread/turns/list" else { return nil }
            return .result(["data": [["id": "older", "status": "completed", "items": []]]])
        }
        defer { daemon.client.stop() }
        daemon.terminals.set([["itemId": "call", "processId": "77", "command": "sleep 60", "cwd": "/repo/topic"]])
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        #expect(await eventually {
            var statuses = core.status().makeAsyncIterator()
            return await statuses.next()?.currentDirectory == "/repo/topic"
        })
    }

    @Test func nativeStatusFollowsCommandDirectory() async throws {
        let daemon = try Daemon { method, _ in
            guard method == "thread/turns/list" else { return nil }
            return .result(["data": [["id": "older", "status": "completed", "items": [
                ["type": "commandExecution", "id": "first", "command": "pwd", "cwd": "/repo", "status": "completed"],
                ["type": "commandExecution", "id": "last", "command": "pwd", "cwd": "/repo/topic", "status": "completed"],
            ]]]])
        }
        defer { daemon.client.stop() }
        let core = try await daemon.client.nativeThread(directory: "/work", resume: daemon.threadID)
        let directory = Mutex<String?>(nil)
        let follow = Task {
            for await status in core.status() { directory.withLock { $0 = status.currentDirectory } }
        }
        defer { follow.cancel() }
        #expect(await eventually { directory.withLock { $0 } == "/repo/topic" })
        let original = core.settingsContext.directory
        let thread = JSONValue.string(daemon.threadID)
        daemon.transport.notify("item/started", ["threadId": thread, "turnId": "new", "item": [
            "type": "commandExecution", "id": "live", "command": "pwd", "cwd": "/repo/other", "status": "inProgress",
        ]])
        #expect(await eventually { directory.withLock { $0 } == "/repo/other" })
        #expect(core.settingsContext.directory == original)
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

    @Test func nativePromptSteersOnlyDuringCurrentSubagentWait() async throws {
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
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"w"}}"#
        try Data((wait + output + "\n").utf8).write(to: file)
        try await core.send(PromptSubmission(text: "later", clientID: "c2"))
        try Data(wait.replacingOccurrences(of: "u1", with: "old").utf8).write(to: file)
        try await core.send(PromptSubmission(text: "later", clientID: "c3"))
        #expect(daemon.transport.requests("thread/queue/delete").isEmpty)
        let steers = daemon.transport.requests("turn/steer")
        #expect(steers.map { $0["clientUserMessageId"] } == ["c1"])
        #expect(steers.first?["expectedTurnId"] == "u1")
        #expect(daemon.transport.requests("thread/queue/add").map { $0["clientUserMessageId"] } == ["c2", "c3"])
    }

    @Test func subagentWaitUsesExplicitTurnBeforeContext() {
        let call = #"{"type":"response_item","payload":{"type":"function_call","namespace":"collaboration","name":"wait_agent","internal_chat_message_metadata_passthrough":{"turn_id":"u2"}}}"#
        let context = #"{"type":"turn_context","payload":{"turn_id":"u1"}}"#
        #expect(RolloutParser.waitingForSubagents(in: Data((call + "\n").utf8), turnID: "u2"))
        #expect(!RolloutParser.waitingForSubagents(in: Data((context + "\n" + call + "\n").utf8), turnID: "u1"))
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
        let shown = try #require(await iterator.next())
        #expect(shown.count == 1)
        daemon.transport.notify("serverRequest/resolved", ["threadId": .string(daemon.threadID), "requestId": 9])
        #expect(await iterator.next() == [])
        daemon.transport.push(approval)
        #expect(await iterator.next()?.count == 1)
        let id = try #require(shown.first?.id)
        #expect(try await core.respond(to: id, with: .deny(message: "")) == .accepted)
        #expect(await iterator.next() == [])
        #expect(daemon.transport.sent.contains { $0["id"] == 9 && $0["result"]?["decision"] == "decline" })
        daemon.transport.push(approval)
        #expect(await iterator.next()?.count == 1)
        daemon.transport.dropConnections()
        #expect(await iterator.next() == [])
        await #expect(throws: AgentError.self) { try await core.respond(to: id, with: .deny(message: "")) }
    }

    @Test func nativeAttachFailureEndsConversationAfterRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/resume", times: CodexThreadCore.retryLimit)
        let core = CodexThreadCore(threadID: daemon.threadID, client: daemon.client, native: true, retryDelay: .milliseconds(1))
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
        #expect(await eventually { collected.notice("problem:attach")?.text.contains("thread/resume broke") == true })
        #expect(await eventually { collected.hasHistory && collected.notice("problem:attach") == nil })
    }

    @Test func historyFailureShowsTheReasonAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/turns/list")
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.notice("problem:history")?.text.contains("thread/turns/list broke") == true })
        #expect(await eventually { collected.hasHistory && collected.notice("problem:history") == nil })
        #expect(collected.conversation.isComplete)
    }

    @Test func modelListFailureShowsAWarningAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("model/list")
        let core = daemon.core()
        let collected = Collected(core)
        #expect(await eventually { collected.notice("problem:models")?.kind == .warning })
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

        let items = Mutex<[ConversationItem]>([])
        let stream = core.subagentConversation(subagent)
        let follow = Task {
            var conversation = Conversation()
            do {
                for try await update in stream {
                    conversation.apply(update)
                    items.withLock { $0 = conversation.items }
                }
            } catch {}
        }
        defer { follow.cancel() }
        let progress = Mutex<SubagentProgress?>(nil)
        let progressStream = core.subagentProgress(subagent)
        let followProgress = Task { do { for try await value in progressStream { progress.withLock { $0 = value } } } catch {} }
        defer { followProgress.cancel() }
        #expect(await eventually { daemon.transport.requests("thread/turns/list").contains { $0["threadId"]?.stringValue == child } })

        let reply = try #require(notifications.firstIndex { $0.0 == "item/agentMessage/delta" && $0.1["threadId"]?.stringValue == child })
        for (method, params) in notifications[(childStarted + 1)...(reply + 2)] { daemon.transport.notify(method, params) }
        #expect(await eventually {
            items.withLock { $0.contains { if case let .assistantText(text) = $0.content { text.hasPrefix("chunk0 chunk1") } else { false } } }
        })
        #expect(collected.conversation.items.allSatisfy { $0.id != "msg_9" }, "child items stay out of the root conversation")

        try await core.interrupt(subagent: subagent)
        #expect(daemon.transport.requests("turn/interrupt") == [
            ["threadId": .string(child), "turnId": "01a27995-9432-7132-91d6-f41be156e607"],
        ])

        for (method, params) in notifications[(reply + 3)...] { daemon.transport.notify(method, params) }
        #expect(await eventually { collected.conversation.subagents.first?.state == .completed })
        #expect(await eventually { progress.withLock { $0?.contextTokens } == 1050 })
        let start = try #require(collected.conversation.items.first { $0.id == subagent.id }?.tool)
        #expect(start.status == .completed)
        #expect(collected.conversation.subagents.first?.durationMilliseconds == 7702)
        let snapshot = await core.subagentSnapshot(subagent)
        #expect(snapshot.1.contextTokens == 1050)
        #expect(snapshot.0.contains { $0.id == "msg_9" })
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

    /// Cores of one connection share the parents of loaded threads: N Codex panes read each thread once, not N times.
    @Test func coresShareTheLookupOfLoadedThreads() async throws {
        let others = (0..<10).map { "u\($0)" }
        let threadID = Mutex<String?>(nil)
        let daemon = try Daemon(extra: { method, _ in
            guard method == "thread/loaded/list", let thread = threadID.withLock({ $0 }) else { return nil }
            return .result(["data": .array(([thread] + others).map(JSONValue.string))])
        })
        defer { daemon.client.stop() }
        threadID.withLock { $0 = daemon.threadID }
        for other in others { daemon.others.set(other, ["id": .string(other), "status": ["type": "idle"]]) }
        let lineage = CodexThreadLineage(client: daemon.client)
        let first = daemon.core(lineage: lineage), second = daemon.core(lineage: lineage)
        let collected = (Collected(first), Collected(second))
        #expect(await eventually { collected.0.hasHistory && collected.1.hasHistory })
        let reads = { @Sendable in daemon.transport.requests("thread/read").filter { $0["threadId"]?.stringValue?.hasPrefix("u") == true } }
        #expect(await eventually { reads().count >= others.count })
        try await Task.sleep(for: .milliseconds(50))
        #expect(reads().count == others.count)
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
        let notice = Mutex<Notice?>(nil)
        let stream = core.subagentConversation(subagent)
        let follow = Task {
            var conversation = Conversation()
            do {
                for try await update in stream {
                    conversation.apply(update)
                    let found = conversation.items.first { $0.id == "problem:history" }
                        .flatMap { if case let .notice(notice) = $0.content { notice } else { nil } }
                    notice.withLock { $0 = found }
                }
            } catch {}
        }
        defer { follow.cancel() }
        let pages = { @Sendable in
            daemon.transport.requests("thread/turns/list").filter {
                $0["threadId"] == "c9" && $0["limit"] == .int(CodexThreadCore.historyPageSize)
            }.count
        }
        #expect(await eventually { pages() == CodexThreadCore.retryLimit })
        #expect(await eventually { notice.withLock { $0?.text.contains("Retrying") == false } })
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
        let id = AgentSessionID(kind: .codex, value: daemon.threadID)
        let pane = PaneID(rawValue: "w1:p1")

        /// A session of a fresh integration (no core yet) and its requests, once its history loaded.
        func open(_ dismissalsURL: URL?) async -> (any AgentSession, SessionRequests) {
            let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil, dismissalsURL: dismissalsURL)
            let session = integration.session(id, pane: pane)
            #expect(await eventually { session.readOnlyReason == nil })
            let conversation = SessionConversation(session)
            #expect(await eventually { conversation.conversation.isComplete })
            return (session, SessionRequests(session))
        }

        let (first, shown) = await open(file)
        #expect(await eventually { shown.latest?.count == 1 })
        let request = try #require(shown.latest?.first)
        #expect(try await first.respond(to: request.id, with: .deny(message: "")) == .accepted)
        let (_, later) = await open(file)
        #expect(await eventually { later.latest != nil })
        try await Task.sleep(for: .milliseconds(50))
        #expect(later.latest == [], "a new core with the stored dismissals")
        let (_, unstored) = await open(nil)
        #expect(await eventually { unstored.latest?.count == 1 }, "without the store the question shows again")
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

@Suite struct CodexIntegrationTests {
    private func agent(_ pane: String, title: String? = nil, cwd: String = "/w", session: String? = nil) -> Agent {
        var agent = Agent(
            id: PaneID(rawValue: pane), terminalID: TerminalID(rawValue: "t"), workspaceID: WorkspaceID(rawValue: "w1"),
            tabID: TabID(rawValue: "w1:t1"), agent: "codex",
            session: session.map { AgentSessionRef(source: "herdr:codex", agent: "codex", kind: "id", value: $0) }
        )
        agent.terminalTitle = title
        agent.cwd = cwd
        return agent
    }

    @Test func resolvedTitleIsReportedToHerdrOnce() async throws {
        let daemon = try Daemon()
        let herdr = FakeHerdrTransport()
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr)
        let pane = agent("w1:p1", title: "proj | \(daemon.threadID)")
        #expect(await integration.resolve([pane]))
        #expect(integration.sessionID(of: pane)?.value == daemon.threadID)
        let reports = herdr.requests.filter { $0.method == "pane.report_agent_session" }
        #expect(reports.count == 1)
        #expect(reports.first?.params["agent_session_id"] == .string(daemon.threadID))
        #expect(reports.first?.params["source"] == "herdr:codex")
        #expect(await !integration.resolve([pane]))
        #expect(herdr.requests.count { $0.method == "pane.report_agent_session" } == 1)
    }

    @Test func titleOfAnotherThreadDropsOurStaleReport() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: FakeHerdrTransport())
        _ = await integration.resolve([agent("w1:p1", title: "proj | \(daemon.threadID)")])
        // Herdr now reports our match, while the pane runs a thread outside the daemon without a rollout file yet.
        let moved = agent("w1:p1", title: "proj | 01a24120-4989-7c82-8ed4-983e8...", session: daemon.threadID)
        _ = await integration.resolve([moved])
        #expect(integration.sessionID(of: moved) == nil)
        #expect(integration.sessionProblem(of: moved)?.message == CodexThreadResolver.unloadedReason("01a24120-4989-7c82-8ed4-983e8"))
    }

    @Test func herdrSessionIsNotReportedBack() async throws {
        let daemon = try Daemon()
        let herdr = FakeHerdrTransport()
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr)
        let pane = agent("w1:p1", session: daemon.threadID)
        _ = await integration.resolve([pane])
        #expect(integration.sessionID(of: pane)?.value == daemon.threadID)
        #expect(herdr.requests.isEmpty)
    }

    @Test func unreachableDaemonIsTheSessionProblem() async throws {
        let transport = FakeCodexTransport()
        transport.setFailConnect("no socket")
        let client = CodexClient(transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20), log: { _ in })
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, herdr: nil)
        let pane = agent("w1:p1", session: "t1")
        _ = integration.session(AgentSessionID(kind: .codex, value: "t1"), pane: pane.id)
        #expect(await eventually { integration.sessionProblem(of: pane)?.message.contains("no socket") == true })
    }

    @Test func unmatchedPaneReportsTheResolverReason() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        let pane = agent("w1:p1")
        _ = await integration.resolve([pane])
        guard case let .unresolved(reason)? = integration.resolution(of: pane.id) else {
            Issue.record("pane resolved")
            return
        }
        #expect(integration.sessionProblem(of: pane)?.message == reason)
    }

    @Test func launchActionAddsThreadIDToTheTitleOnce() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let integration = CodexIntegration(codexHome: home, client: daemon.client, herdr: nil)
        let before = await integration.setup()
        let action = try #require(before.actions.first)
        #expect(action.runsAtLaunch)
        #expect(before.notice == nil)
        #expect(try await action.perform() == CodexIntegration.restartNotice)
        #expect(TerminalTitleConfig.status(codexHome: home) == .installed)
        let after = await integration.setup()
        #expect(after.actions.isEmpty)
        #expect(after.notice == CodexIntegration.restartNotice)
    }

    @Test func setupShowsAnEmptyTitleAsAProblemWithoutAction() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("[tui]\nterminal_title = []\n".utf8).write(to: TerminalTitleConfig.configURL(codexHome: home))
        let setup = await CodexIntegration(codexHome: home, client: daemon.client, herdr: nil).setup()
        #expect(setup.actions.isEmpty)
        let title = try #require(setup.components.first { $0.id == "terminal-title" })
        guard case let .broken(_, reason) = title.state else {
            Issue.record("title state \(title.state)")
            return
        }
        #expect(reason.contains("[]"))
    }

    @Test func setupLeavesAMissingCodexHomeAlone() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        let integration = CodexIntegration(codexHome: home, client: daemon.client, herdr: nil)
        #expect(await integration.setup().actions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test func threadOutsideTheDaemonIsReadOnly() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let otherID = "01a24082-9a2b-73d2-90cc-8dff493f9a5e"
        let home = try RolloutHome([otherID: "cli"])
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        let pane = PaneID(rawValue: "w1:p1")
        let other = AgentSessionID(kind: .codex, value: otherID)
        _ = integration.session(other, pane: pane)
        #expect(await eventually { integration.session(other, pane: pane).readOnlyReason == CodexIntegration.embeddedReason })
        #expect(integration.session(other, pane: pane).capabilities == RolloutSession.capabilities, "read-only: subagents only")
        let unrecorded = AgentSessionID(kind: .codex, value: "unrecorded")
        #expect(integration.session(unrecorded, pane: pane).readOnlyReason == CodexIntegration.unrecordedReason)
        let live = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: pane)
        #expect(live.readOnlyReason == nil)
        #expect(live.capabilities.contains(.interrupt))
    }

    @Test func liveSessionDrivesTheTUIOnlyWithHerdr() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let pane = PaneID(rawValue: "w1:p1")
        let id = AgentSessionID(kind: .codex, value: daemon.threadID)
        let bare = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        _ = bare.session(id, pane: pane)
        #expect(await eventually { bare.session(id, pane: pane).readOnlyReason == nil })
        #expect(bare.session(id, pane: pane).capabilities.isDisjoint(with: CodexTerminal.capabilities))
        #expect(try await bare.session(id, pane: pane).terminalDraft(items: []) == nil)
        let herdr = FakeHerdrTransport()
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr)
        let session = integration.session(id, pane: pane)
        #expect(await eventually { integration.session(id, pane: pane).readOnlyReason == nil })
        #expect(session.capabilities.isSuperset(of: CodexTerminal.capabilities.union(.queuedPrompts)))
        // Every rewind goes through the TUI picker; the server rewind stays only without a TUI to drive.
        #expect(!session.capabilities.contains(.rewind))
        #expect(bare.session(id, pane: pane).capabilities.contains(.rewind))
        #expect(session.opensTerminalDialog(SlashCommand("diff")))
    }

    /// The TUI prefills the prompt a rewind dropped; the history reloads without it, and the takeover still finds it.
    @Test func rewoundPromptStaysKnownForTheTakeover() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let herdr = FakeHerdrTransport()
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr)
        let pane = PaneID(rawValue: "w1:p1")
        let session = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: pane)
        // The chat keeps the conversation open, and with it the core.
        let loaded = Mutex<[ConversationItem]?>(nil)
        let conversation = Task {
            for try await update in session.conversation() {
                if case let .reset(all, isComplete) = update, isComplete, loaded.withLock({ $0 == nil }) {
                    loaded.withLock { $0 = all }
                }
            }
        }
        defer { conversation.cancel() }
        #expect(await eventually { loaded.withLock { $0 != nil } })
        let items = loaded.withLock { $0 } ?? []
        let prompt = try #require(items.last { if case .userPrompt = $0.content { true } else { false } })
        guard case let .userPrompt(text) = prompt.content else { return }
        daemon.transport.notify("thread/reverted", ["threadId": .string(daemon.threadID)])
        #expect(await eventually { integration.rewoundPrompts(of: daemon.threadID).contains { $0.id == prompt.id } })
        let row = text.text.replacingOccurrences(of: "\n", with: " ")
        let screen = "\(String(repeating: "─", count: 40))\r\n› \(row)\r\n\(String(repeating: "─", count: 40))\r\n  footer"
        herdr.setHandler { request in
            request.method == "pane.read" ? ["read": ["text": .string(screen)]] : FakeHerdrTransport.defaultReply(request)
        }
        let draft = try await session.terminalDraft(items: [])
        #expect(draft?.text == text.text)
    }

    /// An embedded TUI started while no daemon runs: the app never resumes its thread, before or after a daemon start.
    @Test func withoutDaemonThreadsAreReadOnlyAlsoAfterTheDaemonStarts() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        daemon.transport.setNoServer("no socket")
        let home = try RolloutHome([daemon.threadID: "cli"])
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        let id = AgentSessionID(kind: .codex, value: daemon.threadID)
        let pane = PaneID(rawValue: "w1:p1")
        let session = integration.session(id, pane: pane)
        let conversation = session.conversation()
        #expect(await eventually { integration.placement(of: daemon.threadID) == .embedded })
        #expect(session.readOnlyReason == CodexIntegration.embeddedReason)
        #expect(session.capabilities == RolloutSession.capabilities)
        #expect(integration.sessionProblem(of: Agent(
            id: pane, terminalID: TerminalID(rawValue: "t"), workspaceID: WorkspaceID(rawValue: "w1"),
            tabID: TabID(rawValue: "w1:t1"), agent: "codex"
        )) == nil)
        daemon.transport.setNoServer(nil)
        #expect(await eventually { !daemon.transport.requests("thread/loaded/list").isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        #expect(integration.placement(of: daemon.threadID) == .embedded)
        #expect(session.readOnlyReason == CodexIntegration.embeddedReason)
        #expect(daemon.transport.requests("thread/resume").isEmpty)
        withExtendedLifetime(conversation) {}
    }

    /// Connected, but the daemon has not listed its threads yet: no live chat until it tells where the thread runs.
    @Test func unlistedThreadIsNotLiveYet() async throws {
        let transport = FakeCodexTransport { method, _ in method == "thread/loaded/list" ? nil : .result([:]) }
        let client = CodexClient(transport: transport, initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(20), log: { _ in })
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, herdr: nil)
        let id = AgentSessionID(kind: .codex, value: "t1")
        let session = integration.session(id, pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { !transport.requests("thread/loaded/list").isEmpty })
        #expect(integration.placement(of: "t1") == .pending)
        #expect(session.capabilities.isEmpty)
        #expect(session.readOnlyReason != nil)
        await #expect(throws: AgentError.self) { try await session.send(PromptSubmission(text: "hi", clientID: "c1")) }
        #expect(transport.requests("turn/start").isEmpty)
    }

    /// The same thread id moves from an embedded TUI into the daemon; one session follows it from the rollout file to
    /// the live thread.
    @Test func sessionFollowsTheThreadIntoTheDaemon() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appending(path: "sessions/2026/12/04")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Fixture.data("rollout-embedded", extension: "jsonl")
            .write(to: day.appending(path: "rollout-2026-12-04T10-03-50-\(daemon.threadID).jsonl"))
        let integration = CodexIntegration(codexHome: home, client: daemon.client, herdr: nil)
        let session = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        var updates = session.conversation().makeAsyncIterator()
        func texts(_ update: ConversationUpdate?) -> [String] {
            guard case let .reset(items, _)? = update else { return [] }
            return items.compactMap { if case let .userPrompt(prompt) = $0.content { prompt.text } else { nil } }
        }
        #expect(try await texts(updates.next()) == ["embedded hello"])
        #expect(session.readOnlyReason == CodexIntegration.embeddedReason)
        daemon.loaded.set(true)
        daemon.transport.notify("thread/started", ["thread": daemon.thread])
        var live: [String] = []
        while let update = try await updates.next() {
            if case let .reset(items, true) = update, !items.isEmpty {
                live = texts(update)
                break
            }
        }
        #expect(!live.isEmpty)
        #expect(!live.contains("embedded hello"))
        #expect(session.readOnlyReason == nil)
        #expect(session.capabilities.contains(.interrupt))
    }

    /// Regression (Codex 0.167.0 TUI, daemon auto-updated to 0.174.0): the updater restarts the daemon, the app
    /// reconnects first and the new daemon does not hold the thread until the TUI reconnects. The thread was created
    /// through the daemon, so it is disconnected, not embedded; the app never resumes it on its own, and follows it
    /// live again once the TUI loads it.
    @Test func daemonRestartDisconnectsTheThreadUntilItsTUIReconnects() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let home = try RolloutHome([daemon.threadID: "vscode"])
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        let session = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        let conversation = session.conversation()
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
        #expect(await eventually { daemon.transport.requests("thread/resume").count == 1 })
        daemon.loaded.set(false)
        daemon.transport.dropConnections()
        #expect(await eventually { daemon.transport.connects == 2 && integration.placement(of: daemon.threadID) == .disconnected })
        #expect(session.readOnlyReason == CodexIntegration.disconnectedReason(thread: daemon.threadID))
        #expect(session.readOnlyReason?.contains("codex resume \(daemon.threadID)") == true)
        #expect(session.capabilities == RolloutSession.capabilities)
        try await Task.sleep(for: .milliseconds(50))
        #expect(daemon.transport.requests("thread/resume").count == 1)
        // A TUI reattaching after a restart loads its thread with a status change only (live, 0.174.0).
        daemon.loaded.set(true)
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": ["type": "idle"]])
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
        #expect(await eventually { daemon.transport.requests("thread/resume").count == 2 })
        #expect(session.readOnlyReason == nil)
        withExtendedLifetime(conversation) {}
    }

    /// A thread this connection never listed becomes live when a status change shows the daemon loaded it.
    @Test func statusChangeOfAnUnlistedThreadLoadsIt() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let home = try RolloutHome([daemon.threadID: "vscode"])
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { integration.placement(of: daemon.threadID) == .disconnected })
        daemon.loaded.set(true)
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": ["type": "idle"]])
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
    }

    /// The daemon stops under a TUI attached to it: no socket, but the thread is not embedded.
    @Test func stoppedDaemonDisconnectsItsThreads() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        daemon.transport.setNoServer("no socket")
        let home = try RolloutHome([daemon.threadID: "vscode"])
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { integration.placement(of: daemon.threadID) == .disconnected })
    }

    /// Regression: the daemon stopped during a turn, so the rollout has no turn end and Herdr still reports the TUI
    /// working ("Reconnecting to server…" spinner). No daemon holds the thread and nothing writes its rollout, so the
    /// turn cannot run: the chat shows it ended, not working.
    @Test func disconnectedThreadEndsItsOpenTurn() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        daemon.transport.setNoServer("no socket")
        let home = try RolloutHome()
        try home.record(daemon.threadID, source: "vscode", openTurn: true)
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        let session = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        let collected = SessionConversation(session)
        #expect(await eventually { integration.placement(of: daemon.threadID) == .disconnected })
        #expect(await eventually { collected.conversation.items.count > 1 })
        let conversation = collected.conversation
        #expect(AgentPhase(agentWorking: true, conversation: conversation) == .idle)
        let blocks = ConversationTurns.blocks(conversation.items, isWorking: false)
        #expect(!blocks.contains { if case let .work(work) = $0 { work.isRunning } else { false } })
        // A writer that turns up (a draining daemon finishing the turn) ends the turn in the rollout; the marker goes.
        try home.completeTurn(daemon.threadID)
        #expect(await eventually(timeout: .seconds(5)) {
            collected.conversation.items.last.map { if case .turnEnded = $0.content { true } else { false } } == true
        })
        #expect(AgentPhase(agentWorking: true, conversation: collected.conversation) == .working)
    }

    /// A TUI with an embedded app-server writes its rollout itself: an open turn there runs, as Herdr reports.
    @Test func embeddedThreadKeepsItsOpenTurnRunning() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        daemon.transport.setNoServer("no socket")
        let home = try RolloutHome()
        try home.record(daemon.threadID, source: "cli", openTurn: true)
        defer { home.remove() }
        let integration = CodexIntegration(codexHome: home.url, client: daemon.client, herdr: nil)
        let session = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        let collected = SessionConversation(session)
        #expect(await eventually { integration.placement(of: daemon.threadID) == .embedded })
        #expect(await eventually { collected.conversation.items.count > 1 })
        #expect(AgentPhase(agentWorking: true, conversation: collected.conversation) == .working)
    }

    /// A TUI before its first prompt has no rollout; its placement follows once the rollout appears.
    @Test func unrecordedThreadFollowsItsRolloutOnceRecorded() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let home = try RolloutHome([:])
        defer { home.remove() }
        let clock = Mutex(Date())
        let integration = CodexIntegration(
            codexHome: home.url, client: daemon.client, herdr: nil, pollInterval: .milliseconds(10), now: { clock.withLock { $0 } }
        )
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        let placements = integration.placements(of: daemon.threadID)
        var iterator = placements.makeAsyncIterator()
        while let placement = await iterator.next(), placement != .unrecorded {}
        try home.record(daemon.threadID, source: "cli")
        clock.withLock { $0 += 4 }
        #expect(await iterator.next() == .embedded)
    }

    /// `thread/revert` unloads and loads the thread again without `thread/started` (verified live on 0.167.0): status
    /// `notLoaded`, then `idle`. The thread stays in the daemon.
    @Test func threadLoadedAgainAfterNotLoadedStaysInTheDaemon() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": ["type": "notLoaded"]])
        #expect(await eventually { integration.placement(of: daemon.threadID) == .unrecorded })
        daemon.transport.notify("thread/status/changed", ["threadId": .string(daemon.threadID), "status": ["type": "idle"]])
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
    }

    @Test func failedListingShowsTheReasonAndRetries() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/loaded/list", times: .max)
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil, retryDelay: .milliseconds(10))
        let id = AgentSessionID(kind: .codex, value: daemon.threadID)
        let session = integration.session(id, pane: PaneID(rawValue: "w1:p1"))
        let pane = agent("w1:p1", session: daemon.threadID)
        #expect(await eventually { integration.sessionProblem(of: pane)?.message.contains("thread/loaded/list broke") == true })
        #expect(session.readOnlyReason?.contains("thread/loaded/list broke") == true)
        daemon.failures.fail("thread/loaded/list", times: 0)
        #expect(await eventually { integration.placement(of: daemon.threadID) == .daemon })
        #expect(integration.sessionProblem(of: pane) == nil)
    }

    @Test func failedThreadReadKeepsTheThreadInTheDaemon() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.failures.fail("thread/read", times: .max)
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { integration.placement(of: daemon.threadID) != .pending })
        #expect(integration.placement(of: daemon.threadID) == .daemon)
    }

    /// The daemon announces a thread between taking the snapshot for the listing and sending the listing.
    @Test func threadStartedDuringListingIsKept() async throws {
        let daemon = try Daemon(loaded: false)
        defer { daemon.client.stop() }
        let transport = daemon.transport
        let thread = daemon.thread
        transport.setHandler { method, _ in
            switch method {
            case "thread/loaded/list":
                transport.notify("thread/started", ["thread": thread])
                return .result(["data": []])
            case "thread/read": return .result(["thread": thread])
            default: return nil
            }
        }
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        _ = integration.session(AgentSessionID(kind: .codex, value: daemon.threadID), pane: PaneID(rawValue: "w1:p1"))
        #expect(await eventually { integration.placement(of: daemon.threadID) != .pending })
        try await Task.sleep(for: .milliseconds(50))
        #expect(integration.placement(of: daemon.threadID) == .daemon)
    }

    /// After `/new` and an app restart, Herdr still reports the thread HerdrView matched before; it must not pin the pane.
    @Test func ownReportsSurviveARestart() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let directory = FileManager.default.temporaryDirectory.appending(path: "codex-reports-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let reports = directory.appending(path: "codex-reports.json")
        let first = CodexIntegration(
            codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: FakeHerdrTransport(), reportsURL: reports
        )
        _ = await first.resolve([agent("w1:p1", title: "proj | \(daemon.threadID)")])
        daemon.loaded.set(false)
        let herdr = FakeHerdrTransport()
        let second = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr, reportsURL: reports)
        let pane = agent("w1:p1", session: daemon.threadID)
        _ = await second.resolve([pane])
        #expect(second.sessionID(of: pane) == nil)
        #expect(herdr.requests.isEmpty)
    }

    @Test func versionMismatchIsASetupNotice() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.transport.setInitializeResult(["userAgent": "codex-tui/9.9.9 (Mac OS)"])
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        let setup = await integration.setup()
        #expect(setup.notice?.contains("9.9.9") == true)
    }

    /// A newer daemon of the same major version only adds optional fields and methods (0.167.0 to 0.174.0, compared
    /// schema by schema), so the auto-updater moving the daemon ahead of the CLI is no problem. A daemon before 0.177.4
    /// lacks fields and methods CodexKit uses.
    @Test(arguments: [
        ("0.177.4", CodexClient.Compatibility.compatible), ("0.178.0", .compatible), ("0.178.0-alpha.2", .compatible),
        ("0.174.0", .older), ("0.167.0", .older), ("1.0.0", .otherMajor), ("0.174", .unreadable), ("dev", .unreadable),
    ])
    func serverVersionCompatibility(_ version: String, _ expected: CodexClient.Compatibility) {
        #expect(CodexClient.compatibility(of: version) == expected)
    }

    @Test func newerDaemonShowsNoNotice() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        daemon.transport.setInitializeResult(["userAgent": "codex_cli_rs/0.178.0 (Mac OS 26.1.0; arm64)"])
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: nil)
        #expect(await integration.setup().notice == nil)
    }
}

/// Slash commands typed into a Codex chat (`CodexThreadSession.send`, `run`).
@Suite struct CodexSlashCommandTests {
    private static let skills: JSONValue = [
        "data": [["cwd": "/p", "skills": [["name": "imagegen", "path": "/s/imagegen/SKILL.md", "scope": "system", "enabled": true]]]],
    ]

    /// A live session of the fixture thread with Herdr, once the daemon placement shows.
    private func liveSession(_ daemon: Daemon, herdr: FakeHerdrTransport = FakeHerdrTransport()) async throws -> any AgentSession {
        let integration = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: daemon.client, herdr: herdr)
        let id = AgentSessionID(kind: .codex, value: daemon.threadID)
        let pane = PaneID(rawValue: "w1:p1")
        let session = integration.session(id, pane: pane)
        #expect(await eventually { session.readOnlyReason == nil })
        #expect(session.capabilities.contains(.slashCommands))
        return session
    }

    private func commandItems(_ conversation: SessionConversation) -> [ConversationItem.Content] {
        conversation.conversation.items.filter { $0.id.hasPrefix("command:") }.map(\.content)
    }

    @Test func reviewWithInstructionsStartsAReviewNotATurn() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let session = try await liveSession(daemon)
        let conversation = SessionConversation(session)
        // An attach that ends after the command reloads the thread, which drops app-only items.
        #expect(await eventually { conversation.conversation.isComplete })
        try await session.send(PromptSubmission(text: "/review focus on auth"))
        let review = try #require(daemon.transport.requests("review/start").first)
        #expect(review["target"] == ["type": "custom", "instructions": "focus on auth"])
        #expect(daemon.transport.requests("turn/start").isEmpty)
        #expect(await eventually { commandItems(conversation) == [.slashCommand(SlashCommand("review", arguments: "focus on auth"))] })
    }

    @Test func mcpShowsTheServersAsCommandOutput() async throws {
        let daemon = try Daemon(extra: { method, _ in
            method == "mcpServerStatus/list"
                ? .result(["data": [["name": "docs", "runtimeStatus": "connected", "authStatus": "unsupported", "tools": [:]]], "nextCursor": .null])
                : nil
        })
        defer { daemon.client.stop() }
        let session = try await liveSession(daemon)
        let conversation = SessionConversation(session)
        // An attach that ends after the command reloads the thread, which drops app-only items.
        #expect(await eventually { conversation.conversation.isComplete })
        try await session.send(PromptSubmission(text: "/mcp"))
        #expect(daemon.transport.requests("mcpServerStatus/list").first?["detail"] == "toolsAndAuthOnly")
        #expect(await eventually {
            commandItems(conversation).contains { if case let .commandOutput(text) = $0 { text.plain.contains("• docs") } else { false } }
        })
    }

    @Test func failedCommandLeavesNoRecord() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "thread/name/set" ? .error(code: -32600, message: "nope") : nil })
        defer { daemon.client.stop() }
        let session = try await liveSession(daemon)
        let conversation = SessionConversation(session)
        await #expect(throws: AgentError.rejected("nope")) { try await session.send(PromptSubmission(text: "/rename x")) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(commandItems(conversation).isEmpty)
    }

    /// A Herdr double whose pane shows the Codex composer, with `typed` text in it.
    private func tuiPane(typed: String? = nil) -> FakeHerdrTransport {
        let rule = String(repeating: "─", count: 40)
        let row = typed.map { "› \($0)" } ?? "› \u{1B}[2mAsk Codex to do anything\u{1B}[0m"
        let screen = "\(rule)\r\n\(row)\r\n\(rule)\r\n  footer"
        let herdr = FakeHerdrTransport()
        herdr.setHandler { request in
            request.method == "pane.read" ? ["read": ["text": .string(screen)]] : FakeHerdrTransport.defaultReply(request)
        }
        return herdr
    }

    @Test func tuiCommandIsTypedIntoThePane() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let herdr = tuiPane()
        let session = try await liveSession(daemon, herdr: herdr)
        let conversation = SessionConversation(session)
        #expect(await eventually { conversation.conversation.isComplete })
        try await session.send(PromptSubmission(text: "/pwd"))
        let prompt = try #require(herdr.requests.first { $0.method == "agent.prompt" })
        #expect(prompt.params["text"] == "/pwd")
        #expect(daemon.transport.requests("turn/start").isEmpty)
        // The TUI prints the result to the terminal only.
        #expect(await eventually {
            commandItems(conversation) == [.slashCommand(SlashCommand("pwd")), .commandOutput(CodexCommandOutput.inTerminal)]
        })
    }

    @Test func tuiCommandWaitsForAnEmptyComposer() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let herdr = tuiPane(typed: "half a prompt")
        let session = try await liveSession(daemon, herdr: herdr)
        let conversation = SessionConversation(session)
        await #expect(throws: AgentError.rejected(CodexTerminalError.composerNotEmpty.localizedDescription)) {
            try await session.send(PromptSubmission(text: "/new"))
        }
        #expect(!herdr.requests.contains { $0.method == "agent.prompt" })
        try await Task.sleep(for: .milliseconds(50))
        #expect(commandItems(conversation).isEmpty)
    }

    /// The TUI refuses `/new` during a turn with a message in the terminal only; `/pwd` runs.
    @Test func tuiCommandRefusedDuringATurnFails() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let herdr = tuiPane()
        let session = try await liveSession(daemon, herdr: herdr)
        let conversation = SessionConversation(session)
        #expect(await eventually { conversation.conversation.isComplete })
        let threadSession = try #require(session as? CodexThreadSession)
        let core = threadSession.integration.liveSession(id: session.id, pane: session.pane).core
        daemon.transport.notify("turn/started", ["threadId": .string(daemon.threadID), "turn": ["id": "t9", "status": "inProgress"]])
        #expect(await eventually { core.activeTurnID == "t9" })
        await #expect(throws: AgentError.self) { try await session.send(PromptSubmission(text: "/new")) }
        #expect(!herdr.requests.contains { $0.method == "agent.prompt" })
        try await session.send(PromptSubmission(text: "/pwd"))
        #expect(herdr.requests.contains { $0.method == "agent.prompt" })
    }

    @Test func skillStartsATurnWithTheSkillItem() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        let session = try await liveSession(daemon)
        let names = await session.commands(projectDirectory: URL(filePath: "/p")).map(\.name)
        #expect(names.contains("imagegen") && names.contains("compact"))
        #expect(daemon.transport.requests("skills/list").first?["cwds"] == ["/p"])
        try await session.send(PromptSubmission(text: "/imagegen a cat"))
        let input = try #require(daemon.transport.requests("turn/start").first?["input"]?.arrayValue)
        #expect(input.map { $0["type"]?.stringValue } == ["text", "skill"])
        #expect(input[0]["text"] == "$imagegen a cat")
        #expect(session.normalizedPromptText("$imagegen  a cat") == session.normalizedPromptText("/imagegen a cat"))
    }

    /// A failed `skills/list` is no empty skill list: the command fails with the reason, and the next use reads again.
    @Test func failedSkillListFailsTheCommandAndRetries() async throws {
        let daemon = try Daemon(extra: { method, _ in method == "skills/list" ? .result(Self.skills) : nil })
        defer { daemon.client.stop() }
        daemon.failures.fail("skills/list", times: 2)
        let session = try await liveSession(daemon)
        let conversation = SessionConversation(session)
        #expect(await eventually { conversation.conversation.isComplete })
        await #expect(throws: AgentError.rejected(
            "Couldn't read the Codex skills (skills/list broke), so /imagegen can't be checked as a skill. Send it again to retry."
        )) { try await session.send(PromptSubmission(text: "/imagegen a cat")) }
        await #expect(throws: AgentError.rejected("skills/list broke")) { try await session.run(SlashCommand("skills")) }
        #expect(daemon.transport.requests("turn/start").isEmpty)
        #expect(daemon.logs.count { $0.contains("skills") && $0.contains("skills/list broke") } == 2)
        try await session.send(PromptSubmission(text: "/imagegen a cat"))
        #expect(daemon.transport.requests("turn/start").first?["input"]?.arrayValue?.first?["text"] == "$imagegen a cat")
    }

    @Test func unknownSlashTextIsAPrompt() async throws {
        let daemon = try Daemon()
        defer { daemon.client.stop() }
        let session = try await liveSession(daemon)
        try await session.send(PromptSubmission(text: "/Users/me/notes.md summarize"))
        #expect(daemon.transport.requests("turn/start").first?["input"]?.arrayValue?.first?["text"] == "/Users/me/notes.md summarize")
        await #expect(throws: AgentError.self) { try await session.run(SlashCommand("nosuchcommand")) }
    }
}
