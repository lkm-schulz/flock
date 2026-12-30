import AgentKit
import HerdrKit
import CodexKit
import Synchronization
import TestSupport
@testable import FlockKit
import Foundation
import Testing

struct CodexRuntimeTests {
    private func request(_ kind: AgentRequest.Kind) -> AgentRequest {
        AgentRequest(id: "codex:1", session: .init(kind: .codex, value: "thread"), created: Date(), kind: kind)
    }

    @Test(arguments: [false, true])
    func additionalFoldersReachStartAndForkIncludingReattach(fork: Bool) async throws {
        let roots: JSONValue = ["/work", "/other folder", "/more"]
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/read", "thread/start", "thread/fork", "thread/resume":
                .result(["thread": ["id": "native", "status": ["type": "idle"]], "runtimeWorkspaceRoots": roots])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        try await runtime.configureFolders(["/other folder", "/more"], newWorktree: false)
        if fork {
            try await runtime.startFork(directory: "/work", fork: SessionFork(sessionID: "source", beforePrompt: nil)) { _ in }
            let deadline = ContinuousClock.now + .seconds(4)
            while transport.requests("thread/resume").isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(transport.requests("thread/resume").first?["runtimeWorkspaceRoots"] == roots)
        } else {
            try await runtime.start(directory: "/work", resume: nil) { _ in }
        }
        let params = try #require(transport.requests(fork ? "thread/fork" : "thread/start").first)
        #expect(params["cwd"] == "/work")
        #expect(params["runtimeWorkspaceRoots"] == roots)
        #expect(params["sandbox"] == nil)
        await runtime.stop()
    }

    @Test func rejectsIgnoredAdditionalFolders() async throws {
        let transport = FakeCodexTransport { _, _ in
            .result(["thread": ["id": "native"], "runtimeWorkspaceRoots": ["/work"]])
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        try await runtime.configureFolders(["/other folder"], newWorktree: false)
        await #expect(throws: AgentError.self) {
            try await runtime.start(directory: "/work", resume: nil) { _ in }
        }
        await runtime.stop()
    }

    @Test func handoffRequiresAnIdleDaemonAndAnEmptyQueue() async throws {
        let state = Mutex((queued: false, idle: true))
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/read", "thread/resume":
                .result(["thread": ["id": "native", "status": ["type": state.withLock { $0.idle } ? "idle" : "active"]]])
            case "thread/queue/list" where state.withLock({ $0.queued }):
                .result(["data": [["id": "q", "input": [["type": "text", "text": "draft"]]]]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let idle = Mutex(false)
        try await runtime.start(directory: "/work", resume: "native") { event in
            if case .status(.idle) = event { idle.withLock { $0 = true } }
            if case .idleWithHistory = event { idle.withLock { $0 = true } }
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while !idle.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await runtime.validateHandoff()
        state.withLock { $0.queued = true }
        await #expect(throws: RuntimeError.self) { try await runtime.validateHandoff() }
        state.withLock { $0 = (false, false) }
        await #expect(throws: AgentError.self) { try await runtime.validateHandoff() }
        #expect(transport.requests("thread/archive").isEmpty)
        await runtime.stop()
    }

    @Test func restoredIdleThreadReportsHistorySeparatelyFromCompletion() async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/read", "thread/resume":
                .result(["thread": ["id": "native", "status": ["type": "idle"]]])
            case "thread/turns/list":
                .result(["data": [["id": "done", "status": "completed", "items": [
                    ["type": "agentMessage", "id": "reply", "text": "Hello"],
                ]]]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let history = Mutex(false)
        try await runtime.start(directory: "/work", resume: "native") { event in
            if case .idleWithHistory = event { history.withLock { $0 = true } }
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while !history.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await runtime.stop()
        #expect(history.withLock { $0 })
    }

    @Test(arguments: [true, false])
    func reportsSettingsOnlyForAThreadItLoads(loaded: Bool) async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/read", "thread/resume": .result(["thread": ["id": "native", "status": ["type": "idle"]]])
            case "thread/loaded/list": .result(["data": loaded ? ["native"] : []])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let seen = Mutex((settings: false, idle: false))
        try await runtime.start(directory: "/work", resume: "native") { event in
            switch event {
            case .settingsLoaded: seen.withLock { $0.settings = true }
            case .status(.idle), .idleWithHistory: seen.withLock { $0.idle = true }
            default: break
            }
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while !seen.withLock({ $0.idle }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await runtime.stop()
        #expect(seen.withLock { $0.idle })
        #expect(seen.withLock { $0.settings } == !loaded)
    }

    /// `archive` and `unarchive` hold the number of requests that fail first.
    @Test(arguments: [
        (archive: 0, unarchive: 0, unarchives: 1, succeeds: true), (archive: 0, unarchive: 2, unarchives: 3, succeeds: true),
        (archive: 1, unarchive: 0, unarchives: 1, succeeds: true), (archive: 1, unarchive: 1, unarchives: 1, succeeds: false),
        (archive: 0, unarchive: 99, unarchives: 5, succeeds: false),
    ])
    func unloadNeverLeavesTheThreadArchivedSilently(archive: Int, unarchive: Int, unarchives: Int, succeeds: Bool) async throws {
        let failures = Mutex(["thread/archive": archive, "thread/unarchive": unarchive])
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": return .result(["thread": ["id": "native", "status": ["type": "idle"]]])
            case "thread/archive", "thread/unarchive":
                let fails = failures.withLock { counts in
                    counts[method, default: 0] -= 1
                    return counts[method, default: 0] >= 0
                }
                return fails ? .error(code: -32600, message: "failed") : .result([:])
            default: return .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        try await runtime.start(directory: "/work", resume: nil) { _ in }
        if succeeds { try await runtime.unload() } else {
            await #expect(throws: AgentError.self) { try await runtime.unload() }
        }
        #expect(transport.requests("thread/unarchive").count == unarchives)
        await runtime.stop()
    }

    @Test func interruptBeforeTurnStartedNotification() async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": .result(["thread": ["id": "native"], "model": "model", "cwd": "/work"])
            case "turn/start": .result(["turn": ["id": "new", "status": "inProgress"]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        try await runtime.start(directory: "/work", resume: nil) { _ in }
        try await runtime.send("hello")
        try await runtime.interrupt()
        #expect(transport.requests("turn/interrupt") == [["threadId": "native", "turnId": "new"]])
        await runtime.stop()
    }

    @Test func nativeCommandsUseThreadDirectoryAndServerRoutes() async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": .result(["thread": ["id": "native"], "model": "model", "cwd": "/work"])
            case "skills/list": .result(["data": [["skills": [["name": "check", "path": "/work/check/SKILL.md"]]]]])
            case "account/rateLimits/read": .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let chat = Mutex(FlockUpdate.Chat())
        try await runtime.start(directory: "/work", resume: nil) { event in chat.withLock { $0.receive(event) } }
        let deadline = ContinuousClock.now + .seconds(4)
        while chat.withLock({ $0.status == "connecting" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let commands = try await runtime.perform(.commands).commands ?? []
        let names = Set(commands.map(\.name))
        #expect(names.isSuperset(of: ["review", "goal", "mcp", "hooks", "skills", "check", "rewind", "effort", "default", "approve"]))
        #expect(!names.contains("vim"))
        #expect(transport.requests("skills/list").first?["cwds"] == ["/work"])
        try await runtime.send("/goal pause")
        try await runtime.send("/mcp verbose")
        try await runtime.send("/hooks")
        try await runtime.send("/approve")
        try await runtime.send("/review")
        try await runtime.send("/review verify")
        await #expect(throws: AgentError.self) { try await runtime.send("/vim") }
        #expect(transport.requests("turn/start").isEmpty)
        #expect(transport.requests("thread/goal/set").first?["status"] == "paused")
        #expect(transport.requests("mcpServerStatus/list").first?["detail"] == "full")
        #expect(transport.requests("hooks/list").first?["threadId"] == "native")
        #expect(transport.requests("review/start").first?["target"] == ["type": "uncommittedChanges"])
        #expect(transport.requests("review/start").last?["target"] == ["type": "custom", "instructions": "verify"])
        #expect(try await runtime.perform(.cycleMode).mode == "plan")
        #expect(transport.requests("thread/settings/update").first?["collaborationMode"]?["mode"] == "plan")
        try await runtime.submit(.init(text: "/check tests", clientID: "client"))
        #expect(transport.requests("turn/start").first?["clientUserMessageId"] == "client")
        #expect(transport.requests("turn/start").first?["input"]?.arrayValue?.last?["type"] == "skill")
        await runtime.stop()
    }

    @Test func idleCompactionConfirmsTheServerQueue() async throws {
        let fail = Mutex(false)
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": .result(["thread": ["id": "native", "status": ["type": "idle"]]])
            case "thread/queue/list" where fail.withLock({ $0 }): .error(code: -32603, message: "Queue unavailable")
            case "account/rateLimits/read": .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let chat = Mutex(FlockUpdate.Chat())
        try await runtime.start(directory: "/work", resume: nil) { event in chat.withLock { $0.receive(event) } }
        let deadline = ContinuousClock.now + .seconds(3)
        while chat.withLock({ $0.status != "idle" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        fail.withLock { $0 = true }
        await #expect(throws: AgentError.self) { try await runtime.compactWhileIdle(by: .now + .seconds(10)) }
        #expect(transport.requests("thread/compact/start").isEmpty)
        fail.withLock { $0 = false }
        #expect(try await !runtime.compactWhileIdle(by: .now - .seconds(1)))
        #expect(try await runtime.compactWhileIdle(by: .now + .seconds(10)))
        #expect(transport.requests("thread/compact/start").count == 1)
        await runtime.stop()
    }

    @Test(arguments: [nil, "now"] as [String?])
    func nativeQueueAndStopActionsTargetTheCurrentSession(draft: String?) async throws {
        let transport = FakeCodexTransport { method, params in
            switch method {
            case "thread/read", "thread/resume": .result(["thread": ["id": "native"]])
            case "thread/queue/list": .result(["data": [["id": "q", "input": [["type": "text", "text": "draft"]]]]])
            case "thread/queue/delete": .result(["deleted": true])
            case "thread/backgroundTerminals/list":
                .result(["data": [["itemId": "shell", "processId": "77", "command": "build", "cwd": "/work"]]])
            case "thread/backgroundTerminals/terminate": .result(["terminated": true])
            case "thread/turns/list" where params["threadId"] == "child":
                .result(["data": [["id": "child-turn", "status": "inProgress", "items": []]]])
            case "account/rateLimits/read": .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            default: .result(["data": []])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let chat = Mutex(FlockUpdate.Chat())
        try await runtime.start(directory: "/work", resume: "native") { event in chat.withLock { $0.receive(event) } }
        let deadline = ContinuousClock.now + .seconds(4)
        while chat.withLock({ $0.conversation?.backgroundShells.first == nil || $0.conversation?.queuedPrompts.first == nil }),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(chat.withLock { $0.conversation?.queuedPrompts.first?.text } == "draft")
        #expect(try await !runtime.compactWhileIdle(by: .now + .seconds(10)))
        #expect(transport.requests("thread/compact/start").isEmpty)
        transport.notify("turn/started", ["threadId": "native", "turn": ["id": "root-turn", "status": "inProgress"]])
        transport.notify("item/completed", [
            "threadId": "native", "turnId": "root-turn",
            "item": ["type": "subAgentActivity", "id": "s", "kind": "started", "agentThreadId": "child", "agentPath": "/root/a"],
        ])
        while chat.withLock({ $0.conversation?.subagents.first == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let child = try #require(chat.withLock { $0.conversation?.subagents.first })
        _ = try await runtime.perform(.sendNow(draft.map { PromptSubmission(text: $0) }))
        let steers = transport.requests("turn/steer")
        #expect(steers.map { $0["expectedTurnId"] } == Array(repeating: "root-turn", count: draft == nil ? 1 : 2))
        #expect(steers.first?["input"] == [["type": "text", "text": "draft"]])
        await #expect(throws: AgentError.self) { try await runtime.perform(.discard(["stale"])) }
        _ = try await runtime.perform(.discard(["draft"]))
        #expect(transport.requests("thread/queue/delete").map { $0["queuedSubmissionId"] } == ["q", "q"])
        _ = try await runtime.perform(.stopSubagent(child.id))
        #expect(transport.requests("turn/interrupt") == [["threadId": "child", "turnId": "child-turn"]])
        await #expect(throws: RuntimeError.self) { try await runtime.perform(.stopSubagent("other")) }
        _ = try await runtime.perform(.stopShell("shell"))
        #expect(transport.requests("thread/backgroundTerminals/terminate") == [["threadId": "native", "processId": "77"]])
        _ = try await runtime.perform(.stopShells)
        #expect(transport.requests("thread/backgroundTerminals/clean") == [["threadId": "native"]])
        await runtime.stop()
    }

    @Test func nativeSessionCanDismissAnAsyncQuestionDuringATurn() async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": .result(["thread": ["id": "native"]])
            case "model/list", "thread/backgroundTerminals/list", "thread/queue/list": .result(["data": []])
            case "account/rateLimits/read": .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            default: .result([:])
            }
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let runtime = CodexRuntime(client: CodexClient(transport: transport), dismissalsURL: url)
        let chat = Mutex(FlockUpdate.Chat())
        try await runtime.start(directory: "/work", resume: nil) { event in
            chat.withLock { $0.receive(event) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while chat.withLock({ $0.status == "connecting" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        transport.notify("turn/started", ["threadId": "native", "turn": ["id": "turn", "status": "inProgress"]])
        transport.notify("item/completed", [
            "threadId": "native", "turnId": "turn",
            "item": ["type": "agentMessage", "id": "item", "text": "Why?", "delivery": "async", "questions": [["title": "Why?"]]],
        ])
        while chat.withLock({ $0.cards?.first == nil || $0.status != "working" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let card = try #require(chat.withLock { $0.cards?.first })
        #expect(chat.withLock { $0.status } == "working")
        let reply = try await runtime.perform(.respond(card.id, .deny(message: "Dismiss")))
        #expect(reply.outcome == .accepted)
        await runtime.stop()
        let saved = try JSONDecoder().decode([[String: JSONValue]].self, from: Data(contentsOf: url))
        #expect(saved.first?["thread"] == "native")
        guard case let .questions(questions) = card.kind else { throw RuntimeError("Missing question") }
        #expect(saved.first?["questions"] == .array(questions.map { .string($0.id) }))
    }

    @Test func restartRequiresTheSameOrphanedDaemon() async throws {
        final class Daemon: CodexDaemonControl {
            let count = Mutex(0)
            func runningPID() -> Int32? { 42 }
            func restart() async throws { count.withLock { $0 += 1 } }
        }
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let daemon = Daemon()
        let recovery = CodexRecovery(home: home, daemon: daemon)
        try FileManager.default.createDirectory(at: recovery.socket.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        await #expect(throws: RuntimeError.self) { try await recovery.restart(pid: 43) }
        try await recovery.restart(pid: 42)
        try Data().write(to: recovery.socket)
        await #expect(throws: RuntimeError.self) { try await recovery.restart(pid: 42) }
        #expect(daemon.count.withLock { $0 } == 1)
    }

    @Test func sidebarTracksBackgroundAgentAndApproval() async throws {
        let transport = FakeCodexTransport { method, _ in
            switch method {
            case "thread/start": .result(["thread": ["id": "native", "status": ["type": "idle"]]])
            case "account/rateLimits/read": .result(["rateLimits": ["primary": ["usedPercent": 10]]])
            case "thread/read": .result(["thread": ["id": "child", "parentThreadId": "native", "status": ["type": "active"]]])
            case "model/list", "thread/backgroundTerminals/list": .result(["data": []])
            default: .result([:])
            }
        }
        let runtime = CodexRuntime(client: CodexClient(transport: transport))
        let chat = Mutex(FlockUpdate.Chat())
        try await runtime.start(directory: "/work", resume: nil) { event in
            chat.withLock { $0.receive(event) }
        }
        func expectStatus(_ expected: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while chat.withLock({ $0.status != expected }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let actual = chat.withLock { $0.status }
            #expect(actual == expected)
        }
        try await expectStatus("idle")
        transport.notify("thread/status/changed", ["threadId": "child", "status": ["type": "active"]])
        try await expectStatus("working")
        transport.notify("thread/status/changed", [
            "threadId": "child", "status": ["type": "active", "activeFlags": ["waitingOnApproval"]],
        ])
        try await expectStatus("blocked")
        transport.notify("thread/status/changed", ["threadId": "child", "status": ["type": "idle"]])
        try await expectStatus("idle")
        await runtime.stop()
    }

    @Test func multiSelectFormsUseStructuredAnswersOnly() throws {
        var form = request(.questions([
            .init(id: "tags", question: "Tags", options: [.init(label: "A"), .init(label: "B")],
                  multiSelect: true, allowsOther: false, formRequired: true),
        ]))
        form.formCancellationID = "cancel"
        var card = CodexRequest(form)
        guard case let .request(_, _, choices, allowsText) = card.event else { Issue.record("Missing request"); return }
        #expect(choices.isEmpty && !allowsText)
        #expect(throws: RuntimeError.self) { try card.answer("A") }
        for values in [[], ["A", "B"]] {
            #expect(try card.validated(.answer(["tags": values])) == .answer(["tags": values]))
        }
    }

    @Test func blockingFormsAllowCancellationAndOptionalAnswers() throws {
        var form = request(.questions([
            .init(id: "name", question: "Name", formRequired: true),
            .init(id: "note", question: "Note", formRequired: false),
        ]))
        form.formCancellationID = "cancel"
        let card = CodexRequest(form)
        #expect(card.displayed.blocksTurn)
        #expect(!card.displayed.requiresExplicitAnswer)
        for response: RequestResponse in [.answer(["name": ["Alex"]]), .deny(message: ""), .choose(optionID: "cancel")] {
            #expect(try card.validated(response) == response)
        }
        #expect(throws: AgentError.self) { try card.validated(.answer([:])) }
        #expect(throws: AgentError.self) { try card.validated(.choose(optionID: "accept")) }
    }

    @Test func asyncQuestionsStayVisibleWithoutBlockingTheTurn() throws {
        var question = request(.questions([.init(id: "q", question: "Which branch?")]))
        let blocking = CodexRequest(question)
        let dismissal = RequestResponse.deny(message: "Dismiss")
        #expect(throws: AgentError.self) { try blocking.validated(dismissal) }
        question.blocksTurn = false
        question.id = "codex-async:item"
        let card = CodexRequest(question)
        #expect(!card.displayed.requiresExplicitAnswer)
        #expect(try card.validated(dismissal) == dismissal)
        var chat = FlockUpdate.Chat()
        chat.receive(.status(.working))
        chat.receive(.cards([card.displayed]))
        #expect(chat.status == "working")
        chat.receive(.status(.done))
        #expect(chat.status == "done")
        #expect(chat.pending(session: question.session) == [card.displayed])
        chat.receive(.cards([card.displayed, blocking.displayed]))
        #expect(chat.status == "blocked")
        chat.receive(.cards([card.displayed]))
        #expect(chat.status == "working")
        chat.receive(.failure("Disconnected"))
        #expect(chat.pending(session: question.session).isEmpty)
    }

    @Test func controlArgumentsAndCustomAnswers() throws {
        #expect(CodexRuntime.isControl("/compact"))
        #expect(!CodexRuntime.isControl("/compact with instructions"))
        #expect(!CodexRuntime.isControl("/rewind two"))
        var card = CodexRequest(request(.questions([
            .init(id: "q", question: "Choose", options: [.init(label: "First")], allowsOther: true)
        ])))
        guard case .request(_, _, _, true) = card.event else { throw RuntimeError("Missing text input") }
        #expect(try card.answer("Other") == .answer(["q": ["Other"]]))
    }

    @Test func approveOnlyAnOfferedDecision() throws {
        let approval = Approval(
            subject: .command(.init(command: "pwd", cwd: "/work")),
            options: [.init(id: "opaque", label: "Allow once", role: .allowOnce)]
        )
        var card = CodexRequest(request(.approval(approval)))
        guard case let .request(id, prompt, choices, _) = card.event else { throw RuntimeError("Missing approval") }
        #expect(prompt.contains("pwd"))
        #expect(prompt.contains("/work"))
        #expect(choices == ["Allow once"])
        #expect(throws: RuntimeError.self) { try card.answer("Always allow") }
        #expect(try card.answer("Allow once") == .choose(optionID: "opaque"))
        #expect(CodexRequest(card.request).id != id)
        #expect(throws: AgentError.self) { try card.validated(.choose(optionID: "unoffered")) }
        #expect(try card.validated(.choose(optionID: "opaque")) == .choose(optionID: "opaque"))
    }

    @Test func questionResponsesStayGroupedAndRotateCardIdentity() throws {
        var card = CodexRequest(request(.questions([
            .init(id: "q1", question: "Choose", options: [.init(label: "First")], allowsOther: false),
            .init(id: "q2", question: "Explain"),
        ])))
        let first = card.id
        #expect(throws: RuntimeError.self) { try card.answer("Unknown") }
        #expect(try card.answer("First") == nil)
        #expect(card.id != first)
        guard case let .request(_, prompt, choices, _) = card.event else { throw RuntimeError("Missing second question") }
        #expect(prompt == "Explain")
        #expect(choices.isEmpty)
        #expect(try card.answer("Details") == .answer(["q1": ["First"], "q2": ["Details"]]))
    }

    @Test func secretAnswerIsNeverForwarded() throws {
        var card = CodexRequest(request(.questions([.init(id: "token", question: "Token?", isSecret: true)])))
        #expect(throws: RuntimeError.self) { try card.answer("plain text") }
        #expect(try card.answer("Skip") == .answer(["token": []]))
        guard case .questions(let questions) = card.displayed.kind else { throw RuntimeError("Missing question") }
        #expect(questions[0].allowsOther == false)
        #expect(throws: AgentError.self) { try card.validated(.answer(["token": ["plain text"]])) }
        #expect(try card.validated(.answer(["token": ["Skip"]])) == .answer(["token": []]))
    }

    @Test func historyIncludesPromptAndResult() {
        let prompt = ConversationItem(id: "a", content: .userPrompt(.init(parts: [.typed("hello")])))
        let reply = ConversationItem(id: "b", content: .assistantText("hi"))
        let end = ConversationItem(id: "c", content: .turnEnded(.init()))
        var chat = FlockUpdate.Chat()
        chat.receive(.conversation(.reset([prompt, reply, end], isComplete: true)))
        #expect(chat.conversation?.items == [prompt, reply, end])
    }
}
