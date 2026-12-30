import AgentKit
import ClaudeKit
@testable import FlockKit
import Foundation
import HerdrKit
import Testing

struct ClaudeRuntimeTests {
    @Test func revokedFolderTrustStopsClaudeBeforeSpawn() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let folder = try ClaudeFolder(directory.path)
        try trust.grant(folder)
        let agent = ClaudeRuntime(binary: "/usr/bin/false", environment: ["CLAUDE_CONFIG_DIR": directory.path], trust: trust)
        try FileManager.default.removeItem(at: trust.url)
        do {
            try await agent.start(directory: folder.path, resume: nil) { _ in }
            Issue.record("Started without folder consent")
        } catch {
            #expect(error.localizedDescription.contains("folder permission changed"))
        }
    }

    @Test(arguments: [(true, nil), (false, nil), (true, "reviewer"), (true, "Reviewer")] as [(Bool, String?)])
    func verifiesClaudeLaunchBeforePublishingSessionID(entered: Bool, role: String?) async throws {
        let accepted = entered && (role == nil || role == "reviewer")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let extra = directory.appending(path: "extra folder")
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let worktree = directory.appending(path: "custom checkout")
        if entered {
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            try markWorktree(worktree)
        }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, os, sys
        if "EXPECTED_ROLE" in os.environ:
            assert sys.argv[sys.argv.index("--agent") + 1] == os.environ["EXPECTED_ROLE"]
        else:
            assert "--agent" not in sys.argv
        assert sys.argv[sys.argv.index("--add-dir") + 1:] == [os.path.abspath("extra folder"), "--worktree"]
        assert json.loads(input())["request_id"] == "init"
        if os.path.isdir("custom checkout"):
            os.chdir("custom checkout")
        print('{"type":"control_response","response":{"subtype":"success","request_id":"init","response":{"agents":[{"name":"reviewer"}]}}}', flush=True)
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var environment = ["CLAUDE_CONFIG_DIR": directory.path]
        environment["EXPECTED_ROLE"] = role
        let agent = ClaudeRuntime(binary: script.path, environment: environment)
        if let role { try await agent.configureRole(role) }
        try await agent.configureFolders([ClaudeFolder(extra.path).path], newWorktree: true)
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        do {
            try await agent.start(directory: ClaudeFolder(directory.path).path, resume: nil) { sink.yield($0) }
            #expect(accepted)
        } catch {
            #expect(!accepted, "\(error.localizedDescription)")
            #expect(error.localizedDescription.contains(entered ? "Reviewer" : "worktree"))
        }
        sink.finish()
        await agent.stop()
        var path: String?
        var identified = false
        for await event in events {
            switch event {
            case .worktreeDirectory(let observed): path = observed
            case .identity:
                let expected = try ClaudeFolder(worktree.path).path
                #expect(path == expected)
                identified = true
            default: break
            }
        }
        #expect(identified == accepted)
        #expect((path != nil) == entered)
    }

    @Test func stoppedTurnLeavesTheQueueToTheNextMessage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "claude")
        try """
        #!/usr/bin/python3 -I
        import json
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def reply(message):
            send(type="control_response", response=dict(subtype="success", request_id=message["request_id"], response={}))
        def end():
            send(type="result", result="", is_error=True, errors=["Interrupted"])
        reply(read())
        read()
        send(type="system", subtype="init")
        reply(read())
        end()
        while True:
            text = read()["message"]["content"]
            send(type="assistant", message=dict(content=[dict(type="text", text="Got " + text)]))
            send(type="result", result="")
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        try await agent.send("First")
        try await agent.send("Queued")
        try await agent.postInterrupt()()
        var replies: [String] = [], ends = 0
        for await event in events {
            if case .message("assistant", let text) = event { replies.append(text) }
            guard case .status(.done) = event else { continue }
            ends += 1
            if ends == 1 {
                #expect(replies.isEmpty)
                try await agent.send("Next")
            } else { break }
        }
        #expect(replies == ["Got Next", "Got Queued"])
        await agent.close()
    }

    /// Runs `body` as Claude Code after the initialization. `body` uses `read`, `send`, and `reply(message, **error)`.
    private func scriptedAgent(_ directory: URL, _ body: String) throws -> ClaudeRuntime {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "claude")
        try ("""
        #!/usr/bin/python3 -I
        import json, sys
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def reply(message, **error):
            send(type="control_response", response=dict(subtype="error" if error else "success", request_id=message["request_id"],
                 response={}, **error))
        reply(read())

        """ + body).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
    }

    @Test func messageDuringATurnClaudeStartedAfterAStopIsSent() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try scriptedAgent(directory, """
        read()
        reply(read())
        send(type="result", result="", is_error=True, errors=["Interrupted"])
        send(type="system", subtype="init")
        read()
        send(type="result", result="Own turn")
        text = read()["message"]["content"]
        send(type="assistant", message=dict(content=[dict(type="text", text="Got " + text)]))
        send(type="result", result="")
        sys.stdin.read()
        """)
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        try await agent.send("First")
        try await agent.postInterrupt()()
        var stopped = false, received = false
        for await event in events {
            if case .status(.done) = event { stopped = true }
            if stopped, case .status(.working) = event, !received {
                try await agent.send("During")
                // Lets the script end its own turn.
                Task { _ = try? await agent.renameSession(to: "x") }
                received = true
            }
            if case .message("assistant", "Got During") = event {
                await agent.close()
                return
            }
        }
        Issue.record("The queued message was not sent")
        await agent.close()
    }

    @Test(arguments: [true, false])
    func interruptStopsBackgroundSubagents(accepted: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = try scriptedAgent(directory, """
        read()
        send(type="assistant", message=dict(content=[dict(type="tool_use", id="worker", name="Agent",
             input=dict(description="Explore", run_in_background=True))]))
        send(type="system", subtype="task_started", task_id="task", tool_use_id="worker")
        send(type="result", result="Ready")
        interrupt, stop = read(), read()
        assert interrupt["request"]["subtype"] == "interrupt"
        assert stop["request"] == dict(subtype="stop_task", task_id="task"), stop
        reply(interrupt)
        if \(accepted ? "True" : "False"):
            send(type="system", subtype="task_notification", status="stopped", task_id="task", tool_use_id="worker")
            reply(stop)
        else:
            reply(stop, error="Stop rejected")
        sys.stdin.read()
        """)
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        try await agent.send("Start")
        for await event in events { if case .status(.done) = event { break } }
        let confirmation = try await agent.postInterrupt()
        if accepted { try await confirmation() } else {
            await #expect { try await confirmation() } throws: { $0.localizedDescription == "Subagent Explore: Stop rejected" }
        }
        await agent.close()
    }

    @Test func usageIsScopedToEachLiveTurn() throws {
        var feed = ClaudeConversationFeed()
        var chat = FlockUpdate.Chat()
        func receive(_ event: AgentEvent) { chat.receive(event) }
        func response(_ id: String, _ count: Int) throws {
            try feed.receive(["type": "assistant", "message": [
                "id": .string(id), "model": "sonnet", "usage": [
                    "input_tokens": .int(count), "cache_read_input_tokens": 2, "cache_creation_input_tokens": 1,
                    "output_tokens": 4
                ], "content": [["type": "text", "text": "Answer"]]
            ]], emit: receive)
        }
        try response("first", 10)
        try response("first", 10)
        feed.record(.notice(Notice(kind: .info, text: "Working")), emit: receive)
        feed.record(.compactBoundary(summary: nil), emit: receive)
        try response("second", 20)
        feed.record(.notice(Notice(kind: .info, text: "Finished")), emit: receive)
        feed.record(.turnEnded(durationMilliseconds: 300), emit: receive)
        try response("third", 3)
        feed.record(.turnEnded(durationMilliseconds: 100), emit: receive)
        let usages = chat.conversation?.items.compactMap { item -> TurnUsage? in
            guard case .turnEnded(let end) = item.content else { return nil }
            return end.usage
        }
        let blocks = ConversationTurns.blocks(chat.conversation?.items ?? [], isWorking: false)
        let replies = blocks.compactMap { block -> TurnUsage? in
            guard case .reply(let items) = block else { return nil }
            return items.last?.usage
        }
        #expect(replies == usages)
        #expect(usages == [
            TurnUsage(requests: 2, input: 36, cachedInput: 4, cacheWrite: 2, output: 8),
            TurnUsage(requests: 1, input: 6, cachedInput: 2, cacheWrite: 1, output: 4),
        ])
    }

    @Test func streamingOutputBeforeTranscriptRecord() {
        let events: [JSONValue] = [
            ["type": "content_block_start", "content_block": ["type": "tool_use"]],
            ["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "Thinking"]],
        ]
        for event in events {
            var stream = ClaudeStream()
            var started = false
            stream.consume(["type": "stream_event", "event": event]) { if case .outputStarted = $0 { started = true } }
            #expect(started)
        }
    }

    @Test func answersEachQuestionBeforeSendingOneResponse() throws {
        let request: JSONValue = [
            "subtype": "can_use_tool", "tool_name": "AskUserQuestion",
            "input": ["questions": [
                ["question": "Scope?", "options": [["label": "All"], ["label": "One"]]],
                ["question": "Platforms?", "multiSelect": true, "options": [["label": "Mac"], ["label": "Linux"]]],
            ]],
        ]
        var prompt = try #require(ClaudePermission(id: "42", request: request))
        #expect(prompt.choices == ["All", "One"])
        #expect(try prompt.answer("One") == nil)
        #expect(prompt.choices.isEmpty)
        #expect(prompt.prompt.contains("Platforms?"))
        let answer = try #require(try prompt.answer("Mac, Linux"))
        let response = answer["response"]
        #expect(response?["request_id"] == "42")
        #expect(response?["response"]?["updatedInput"]?["questions"] == request["input"]?["questions"])
        #expect(response?["response"]?["updatedInput"]?["answers"] == ["Scope?": "One", "Platforms?": "Mac, Linux"])
    }

    @Test func rejectsUnknownPermissionDecisionsAndUnsupportedRequests() throws {
        #expect(ClaudePermission(id: "1", request: ["subtype": "other"]) == nil)
        let request: JSONValue = ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "pwd"]]
        var permission = try #require(ClaudePermission(id: "1", request: request))
        #expect(throws: RuntimeError.self) { try permission.answer("yes") }
        let reply = try #require(try permission.answer("Deny"))
        #expect(reply["response"]?["response"]?["behavior"] == "deny")
    }

    @Test(arguments: [nil, "first", "second"] as [String?])
    func forkRestoresIndependentHistory(before: String?) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = directory.appending(path: "projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = UUID().uuidString.lowercased()
        let original = project.appending(path: "\(source).jsonl")
        let history = #"""
        {"type":"user","uuid":"first","message":{"role":"user","content":"one"}}
        {"type":"assistant","uuid":"reply","parentUuid":"first","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}
        {"type":"user","uuid":"abandoned","parentUuid":"reply","message":{"role":"user","content":"discarded"}}
        {"type":"user","uuid":"second","parentUuid":"reply","message":{"role":"user","content":"two"}}
        """#
        try history.write(to: original, atomically: true, encoding: .utf8)
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys, pathlib
        session = sys.argv[sys.argv.index("--session-id") + 1]
        assert sys.argv[sys.argv.index("--agent") + 1] == "reviewer"
        assert sys.argv[sys.argv.index("--model") + 1] == "sonnet"
        assert sys.argv[sys.argv.index("--effort") + 1] == "high"
        if "--resume" in sys.argv:
            assert "--fork-session" in sys.argv
            assert pathlib.Path(sys.argv[sys.argv.index("--resume") + 1]).stem == session
        assert json.loads(input())["request_id"] == "init"
        print('{"type":"control_response","response":{"subtype":"success","request_id":"init","response":{"agents":[{"name":"reviewer"}]}}}', flush=True)
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let expected = before == "first" ? [] : before == "second" ? ["one", "ok"] : ["one", "ok", "two"]
        var resume: String?
        for _ in 0..<2 {
            let agent = ClaudeRuntime(binary: script.path, environment: ["CLAUDE_CONFIG_DIR": directory.path])
            let (events, sink) = AsyncStream<AgentEvent>.makeStream()
            try await agent.configureRole("reviewer")
            await agent.prepareFork(ForkSettings([
                .init(id: .model, label: "Model", current: "sonnet"), .init(id: .effort, label: "Effort", current: "high"),
            ]))
            if let resume, before == "first" {
                try await agent.startEmpty(directory: directory.path, previousID: resume) { sink.yield($0) }
            } else if let resume {
                try await agent.start(directory: directory.path, resume: resume) { sink.yield($0) }
            } else {
                let fork = SessionFork(sessionID: source, beforePrompt: before)
                try await agent.startFork(directory: directory.path, fork: fork) { sink.yield($0) }
                #expect(try String(contentsOf: original, encoding: .utf8) == history)
                try FileManager.default.removeItem(at: original)
            }
            sink.finish()
            await agent.stop()
            var messages: [String]?
            var identity: String?
            for await event in events {
                if case .history(let items) = event { messages = items.map { $0.text } }
                if case .identity(let id) = event { identity = id }
            }
            #expect((messages ?? []) == expected)
            let child = try #require(identity)
            #expect(child != source)
            if let resume { #expect(child == resume) }
            resume = child
        }
    }

    @Test func streamThroughSubprocess() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, os, sys, uuid
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def ack(kind):
            message = read()
            assert message["request"]["subtype"] == kind
            send(type="control_response", response=dict(subtype="success", request_id=message["request_id"]))
            return message["request"]
        assert "HERDR_PANE_ID" not in os.environ
        assert "HERDR_VIEW_DIR" in os.environ
        assert sys.argv[sys.argv.index("--permission-prompt-tool") + 1] == "stdio"
        assert "--include-partial-messages" in sys.argv
        assert "--allow-dangerously-skip-permissions" in sys.argv
        assert "--dangerously-skip-permissions" not in sys.argv
        assert "--permission-mode" not in sys.argv
        diagnostic = "[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=tool_use"
        session = sys.argv[-1]
        uuid.UUID(session)
        if "--resume" in sys.argv:
            send(type="result", is_error=True, errors=[diagnostic, "Not found"])
            sys.exit(1)
        assert "--session-id" in sys.argv
        hook = ack("initialize")["hooks"]["PostToolUse"][0]
        assert "Bash" in hook["matcher"].split("|")
        ack("set_model")
        ack("set_permission_mode")
        prompt = read()
        assert prompt["session_id"] == session
        assert prompt["message"] == dict(role="user", content="Hello")
        send(type="stream_event", event=dict(type="content_block_start", content_block=dict(type="text", text="Hi")))
        send(type="stream_event", event=dict(type="content_block_delta", delta=dict(type="text_delta", text="!")))
        send(type="assistant", message=dict(content=[dict(type="text", text="Hi!")]))
        send(type="control_request", request_id="test", request=dict(subtype="can_use_tool", tool_name="Bash", input=dict(command="pwd")))
        reply = read()
        assert reply["type"] == "control_response"
        assert reply["response"]["request_id"] == "test"
        assert reply["response"]["response"] == dict(behavior="allow", updatedInput=dict(command="pwd"))
        send(type="control_request", request_id="folder", request=dict(
             subtype="hook_callback", callback_id=hook["hookCallbackIds"][0],
             input=dict(hook_event_name="PostToolUse", tool_name="Bash", cwd="/repo/linked")))
        assert read() == dict(type="control_response", response=dict(subtype="success", request_id="folder", response={}))
        os.makedirs("projects/test")
        with open(f"projects/test/{session}.jsonl", "w") as f:
            print(json.dumps(dict(type="pr-link", prNumber=38, prUrl="https://example.org/pull/38")), file=f)
            print(json.dumps(dict(type="ai-title", aiTitle="Generated")), file=f)
        rename = read()
        assert rename["type"] == "control_request"
        assert rename["request"] == dict(subtype="rename_session", title="Custom", source="host")
        send(type="system", subtype="session_title_changed", title="Custom", session_id=session)
        send(type="control_response", response=dict(subtype="success", request_id=rename["request_id"]))
        send(type="result", result="Hi!", is_error=False)
        assert read()["type"] == "user"
        ack("interrupt")
        send(type="user", message=dict(role="user", content=[dict(type="text", text="[Request interrupted by user]")]))
        send(type="result", subtype="error_during_execution", is_error=True, errors=[diagnostic], stop_reason="tool_use")
        assert read()["type"] == "user"
        send(type="result", result="Interrupted", is_error=True, errors=[diagnostic])
        assert read()["type"] == "user"
        failure = "API Error: Connection failed (ENOTFOUND)"
        send(type="assistant", uuid=str(uuid.uuid4()), error="unknown",
             message=dict(role="assistant", model="<synthetic>", content=[dict(type="text", text=failure)]))
        send(type="result", is_error=True, errors=[diagnostic], result=failure)
        send(type="system", subtype="init", session_id=session)
        send(type="result", is_error=True, errors=[diagnostic], result="")
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: [
            "HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path, "HERDR_PANE_ID": "legacy",
        ])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        try await agent.send("/model sonnet")
        try await agent.send("/mode plan")
        try await agent.send("Hello")
        var chat = FlockUpdate.Chat()
        var session: String?
        var completed = 0
        for await event in events {
            chat.receive(event)
            if case .identity(let value) = event { session = value }
            if case .conversation(.title("Generated")) = event {
                #expect(chat.details?.currentDirectory == "/repo/linked")
                #expect(chat.details?.recentDirectories == ["/repo/linked"])
                let renamed = try await agent.renameSession(to: "Custom")
                #expect(renamed)
            }
            if case .request(let id, let prompt, _, _) = event {
                #expect(prompt.contains("pwd"))
                try await agent.answer(id: id, choice: "Allow")
                await #expect(throws: RuntimeError.self) { try await agent.answer(id: id, choice: "Allow") }
            }
            if case .failure(let message) = event { Issue.record(Comment(rawValue: message)); break }
            if case .status(.done) = event {
                completed += 1
                if completed == 5 { break }
                if completed == 4 {
                    let failure = "API Error: Connection failed (ENOTFOUND)"
                    let items = try #require(chat.conversation?.items)
                    #expect(items.last?.content == .notice(Notice(kind: .apiError, text: failure)))
                    guard case .userPrompt = items.dropLast().last?.content else {
                        Issue.record("Expected one error notice after the prompt")
                        break
                    }
                    #expect(chat.messages.filter { $0.text == failure }.map(\.role) == ["system"])
                    continue
                }
                if completed == 3 {
                    #expect(chat.messages.last?.text == "Interrupted")
                    try await agent.send("Retry")
                    continue
                }
                if completed == 2 {
                    let items = try #require(chat.conversation?.items)
                    let notices = items.compactMap { item in
                        if case let .notice(notice) = item.content { return notice }
                        return nil
                    }
                    #expect(notices.map(\.kind) == [.interrupted])
                    #expect(chat.messages.last?.text == "Request interrupted by user")
                    try await agent.send("Continue")
                    continue
                }
                #expect(chat.requests.isEmpty)
                #expect(chat.messages.filter { $0.role == "assistant" }.map(\.text) == ["Hi!"])
                #expect(chat.messages.filter { $0.role == "user" }.map(\.text) == ["Hello"])
                try await agent.send("Run pwd")
                try await agent.interrupt()
            }
        }
        await agent.stop()
        #expect(completed == 5)
        #expect(chat.conversation?.title == "Custom")
        #expect(chat.details?.pullRequest?.number == 38)
        #expect(chat.details?.pullRequest?.url?.absoluteString == "https://example.org/pull/38")
        #expect(chat.messages.last?.text == "Claude Code ended the turn with an error.")
        let id = try #require(session)
        let project = directory.appending(path: "projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let saved = #"""
        {"type":"custom-title","customTitle":"Custom"}
        {"type":"ai-title","aiTitle":"Generated"}
        {"type":"user","uuid":"u1","message":{"content":"Hello"}}
        {"type":"assistant","parentUuid":"u1","uuid":"a1","message":{"content":[{"type":"text","text":"Hi!"}]}}

        """#
        try saved.write(to: project.appending(path: id + ".jsonl"), atomically: true, encoding: .utf8)
        let (resumed, historySink) = AsyncStream<AgentEvent>.makeStream()
        do {
            try await agent.start(directory: directory.path, resume: id) { historySink.yield($0) }
            Issue.record("An invalid resume must not create a new session")
        } catch {
            #expect(error.localizedDescription == "Not found")
        }
        historySink.finish()
        var history = FlockUpdate.Chat()
        for await event in resumed { history.receive(event) }
        #expect(history.conversation?.title == "Custom")
        #expect(history.messages.map(\.text) == ["Hello", "Hi!"])
        await agent.stop()
    }

    @Test func typedDecisionsValidateOfferedAnswers() throws {
        let request: JSONValue = [
            "subtype": "can_use_tool", "tool_name": "AskUserQuestion",
            "input": ["questions": [
                ["question": "Scope?", "options": [["label": "All"], ["label": "One"]]],
                ["question": "Platforms?", "multiSelect": true, "options": [["label": "Mac"], ["label": "Linux"]]],
            ]],
        ]
        let permission = try #require(ClaudePermission(id: "1", request: request, session: "current"))
        #expect(permission.card.session.value == "current")
        #expect(throws: AgentError.self) { try permission.reply(.answer(["Scope?": ["One"]])) }
        #expect(throws: AgentError.self) { try permission.reply(.answer(["Scope?": ["One", "All"], "Platforms?": ["Mac"]])) }
        let answer = try permission.reply(.answer(["Scope?": ["One"], "Platforms?": ["Mac", "Linux"]]))
        #expect(answer["response"]?["response"]?["updatedInput"]?["answers"] == ["Scope?": "One", "Platforms?": "Mac, Linux"])
        let plan = try #require(ClaudePermission(id: "2", request: [
            "subtype": "can_use_tool", "tool_name": "ExitPlanMode", "input": ["plan": "# Implement"],
        ]))
        let bypass = try plan.reply(.choose(optionID: "bypassPermissions"))
        #expect(bypass["response"]?["response"]?["updatedPermissions"]?.arrayValue?.first?["mode"] == "bypassPermissions")
        #expect(throws: AgentError.self) { try plan.reply(.choose(optionID: "unknown")) }
        let approved = try plan.reply(.choose(optionID: "acceptEdits"))
        #expect(approved["response"]?["response"]?["updatedPermissions"]?.arrayValue?.first?["mode"] == "acceptEdits")
    }

    @Test func syntheticReplyKeepsContext() {
        var details = ClaudeStatus()
        details.consume(["type": "assistant", "message": ["model": "claude-opus-5-6", "usage": [
            "input_tokens": 10, "cache_read_input_tokens": 90, "output_tokens": 5,
        ]]])
        details.consume(["type": "assistant", "message": ["model": "<synthetic>", "usage": [
            "input_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 0,
        ]]])
        #expect(details.status.contextTokens == 105)
        #expect(details.status.promptCache?.isWarm == true)
    }

    @Test func apiFailurePreservesMeasuredContext() {
        var details = ClaudeStatus()
        details.consume(["type": "assistant", "message": ["model": "sonnet", "usage": [
            "input_tokens": 10, "cache_read_input_tokens": 38, "output_tokens": 2,
        ]]])
        details.consume(["type": "result", "modelUsage": ["sonnet": ["contextWindow": 200]]])
        details.consume(["type": "assistant", "error": "unknown", "message": ["model": "<synthetic>", "usage": [
            "input_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0, "output_tokens": 0,
        ]]])
        details.consume(["type": "result", "is_error": true])
        let status = details.snapshot()
        #expect(status.contextTokens == 50)
        #expect(status.contextUsedPercentage == 25)
        #expect(status.promptCache?.isWarm == true)

        details.consume(["type": "assistant", "message": ["model": "sonnet", "usage": ["input_tokens": 12]]])
        #expect(details.snapshot().contextTokens == 12)
    }

    @Test func contextWindowBelongsToModelOfLastRequest() {
        func request(_ model: String) -> JSONValue {
            ["type": "assistant", "message": ["model": .string(model), "usage": ["input_tokens": 50]]]
        }
        var details = ClaudeStatus()
        details.consume(["type": "system", "model": "claude-opus-5-6[1m]"])
        details.consume(request("claude-opus-5-6"))
        details.consume(["type": "result", "modelUsage": [
            "claude-opus-5-6[1m]": ["contextWindow": 1000], "claude-opus-5-6": ["contextWindow": 200], "claude-haiku-5-5": ["contextWindow": 100],
        ]])
        #expect(details.snapshot().contextUsedPercentage == 5)

        // A model picked without a request keeps the values of the last request.
        details.model = "claude-sonnet-5-6"
        let picked = details.snapshot()
        #expect(picked.contextUsedPercentage == 5)
        #expect(ReportedContext(picked) == ReportedContext(tokens: 50, window: 1000, model: "claude-opus-5-6[1m]"))

        details.consume(request("claude-sonnet-5-6"))
        #expect(details.snapshot().contextWindowSize == nil)
        #expect(details.snapshot().contextUsedPercentage == nil)
        details.consume(["type": "result", "modelUsage": ["claude-sonnet-5-6[1m]": ["contextWindow": 500]]])
        #expect(details.snapshot().contextUsedPercentage == 10)
    }

    @Test func pickedModelKeepsStoredWindowAfterRestart() async throws {
        let index = MessageIndex(url: nil)
        await index.record(.init(tokens: 50, window: 1000, model: "claude-opus-5-6[1m]"), session: "s")
        var details = ClaudeStatus()
        details.restore(model: "claude-opus-5-6", tokens: 60)
        details.model = "claude-sonnet-5-6"
        await index.record(try #require(ReportedContext(details.snapshot())), session: "s")
        #expect(try await index.contexts()["s"] == .init(tokens: 60, window: 1000, model: "claude-opus-5-6[1m]"))
    }

    /// Model labels come from the `initialize` models; superseded models (`overflow`) go to the Other submenu.
    @Test func statusNamesModelsAndMarksSuperseded() {
        var details = ClaudeStatus()
        details.initialize(["models": [
            ["value": "default", "resolvedModel": "claude-opus-5-5", "displayName": "Default (recommended)"],
            ["value": "opus", "resolvedModel": "claude-opus-5-5", "displayName": "Opus 5.5"],
            ["value": "claude-opus-4-8", "resolvedModel": "claude-opus-4-8", "displayName": "Opus 4.8", "overflow": true],
        ]])
        details.consume(["type": "system", "model": "claude-opus-5-5"])
        let model = details.snapshot().setting(.model)
        #expect(model?.current == "claude-opus-5-5")
        #expect(model?.displayValue == "Opus 5.5")
        #expect(model?.options.map(\.isSecondary) == [false, false, true])
        details.consume(["type": "system", "model": "claude-opus-4-8"])
        #expect(details.snapshot().setting(.model)?.displayValue == "Opus 4.8")
        details.consume(["type": "system", "model": "claude-sonnet-5"])
        #expect(details.snapshot().setting(.model)?.displayValue == "Sonnet 5")
    }

    private func markWorktree(_ root: URL) throws {
        let metadata = root.appending(path: "common/worktrees/topic")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try "../..".write(to: metadata.appending(path: "commondir"), atomically: true, encoding: .utf8)
        try "gitdir: \(metadata.path)".write(to: root.appending(path: ".git"), atomically: true, encoding: .utf8)
    }

    @Test func statusTracksWorktreeAndAccountChanges() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let nested = root.appending(path: "child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try markWorktree(root)
        var details = ClaudeStatus()
        details.mode = .default
        #expect(details.snapshot().setting(.mode)?.options.contains { $0.id == "bypassPermissions" && $0.isSelectable } == true)
        details.directory(nested.path)
        #expect(details.snapshot().worktree == root.lastPathComponent)
        details.consume(["type": "system", "cwd": "/", "fast_mode_state": "off"])
        #expect(details.snapshot().worktree == nil)
        #expect(details.snapshot().fastMode == false)
        details.usage(["rate_limits": ["spend_limit": ["used_percentage": 21, "used_usd": 42, "limit_usd": 200]]])
        #expect(details.snapshot().spendLimit == SpendLimit(usedPercentage: 21, usedUSD: 42, limitUSD: 200))
        details.usage(["rate_limits": ["extra_usage": ["is_enabled": true, "currency": "EUR", "used_credits": 50, "utilization": 10]]])
        #expect(details.snapshot().spendLimit == SpendLimit(usedPercentage: 10, period: "monthly"))
        details.usage(["rate_limits": ["extra_usage": ["is_enabled": false]]])
        #expect(details.snapshot().spendLimit == nil)
    }

    @Test func restoredActivityUsesOnlySuccessfulEditsOnTheRetainedBranch() {
        var details = ClaudeStatus()
        details.directory("/repo")
        let edit = ToolCall(id: "e", name: "Edit", input: ["file_path": "/other/src/test.swift"], result: ToolResult(content: ""))
        let failed = ToolCall(id: "f", name: "Write", input: ["file_path": "/failed/test"], result: ToolResult(content: "", isError: true))
        details.restoreActivity([.init(id: "a", content: .toolCall(edit)), .init(id: "b", content: .toolCall(failed))])
        #expect(details.status.recentDirectories == ["/other/src"])
        details.restoreActivity([])
        #expect(details.status.recentDirectories == nil)
        #expect(details.status.currentDirectory == "/repo")
    }

    @Test func toolFoldersDistinguishSessionChangesFromActivity() {
        var details = ClaudeStatus()
        details.directory("/repo")
        details.postToolUse(["tool_name": "EnterWorktree", "tool_response": ["worktreePath": "/repo/topic"]])
        #expect(details.status.currentDirectory == "/repo/topic")
        details.postToolUse(["tool_name": "ExitWorktree", "tool_response": [
            "worktreePath": "/repo/topic", "restoredCwd": "/repo",
        ]])
        #expect(details.status.currentDirectory == "/repo")
        details.postToolUse(["tool_name": "Bash", "cwd": "/repo/src"])
        details.postToolUse(["tool_name": "Write", "tool_response": ["filePath": "/other/src/test.swift"]])
        details.postToolUse(["tool_name": "Edit", "tool_input": ["file_path": "relative/test.swift"]])
        details.postToolUse(["tool_name": "Bash", "cwd": "/child", "agent_id": "subagent"])
        details.postToolUse(["tool_name": "Bash", "cwd": "relative"])
        #expect(details.status.currentDirectory == "/repo/src")
        #expect(details.status.recentDirectories == ["/child", "/other/src", "/repo/src"])
    }

    @Test func usageWindowsFromReplyAndEvents() {
        let reset = Date(timeIntervalSince1970: 1_797_943_200)
        var details = ClaudeStatus()
        details.usage(["rate_limits": [
            "five_hour": ["utilization": 11, "resets_at": "2026-12-22T12:40:00+00:00"],
            "seven_day": ["utilization": 2, "resets_at": "2026-12-28T01:00:00.123456+00:00"],
            "seven_day_opus": nil,
        ]])
        #expect(details.status.rateLimit(windowMinutes: RateLimit.fiveHours) == RateLimitWindow(usedPercentage: 11, resetsAt: reset))
        #expect(details.status.rateLimit(windowMinutes: RateLimit.sevenDays)?.usedPercentage == 2)
        #expect(details.status.rateLimit(windowMinutes: RateLimit.sevenDays)?.resetsAt != nil)

        details.consume(["type": "rate_limit_event", "rate_limit_info": [
            "rateLimitType": "five_hour", "resetsAt": 1_797_943_200,
            "unifiedWindows": ["five_hour": ["utilization": 0.25, "resetsAt": 1_797_943_200],
                               "seven_day": ["utilization": 0.5, "resetsAt": 1_798_419_600]],
        ]])
        #expect(details.status.rateLimits.map(\.windowMinutes) == [RateLimit.fiveHours, RateLimit.sevenDays])
        #expect(details.status.rateLimits.map(\.usage.usedPercentage) == [25, 50])
        #expect(details.status.rateLimits.first?.usage.resetsAt == reset)

        details.consume(["type": "rate_limit_event", "rate_limit_info": ["rateLimitType": "five_hour", "resetsAt": 1_797_943_200]])
        #expect(details.status.rateLimit(windowMinutes: RateLimit.fiveHours)?.usedPercentage == 25)
        details.consume(["type": "rate_limit_event", "rate_limit_info": ["rateLimitType": "five_hour", "utilization": 0.75]])
        #expect(details.status.rateLimit(windowMinutes: RateLimit.fiveHours)?.usedPercentage == 75)
    }

    @Test(arguments: [("medium", "medium"), (nil, "low")] as [(String?, String)])
    func effortInUseReplacesTheTranscriptEffort(applied: String?, expected: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = directory.appending(path: "projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let reply = applied.map { #"dict(subtype="success", response=dict(applied=dict(effort="\#($0)")))"# }
            ?? #"dict(subtype="error", error="Unsupported")"#
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys
        def answer(response):
            message = json.loads(input())
            response["request_id"] = message["request_id"]
            print(json.dumps(dict(type="control_response", response=response)), flush=True)
            return message["request"]
        answer(dict(subtype="success", response=dict(models=[])))
        assert answer(\#(reply))["subtype"] == "get_settings"
        assert answer(dict(subtype="success", response={}))["subtype"] == "get_usage"
        assert answer(dict(subtype="success", response={}))["settings"]["effortLevel"] == "high"
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let id = UUID().uuidString.lowercased()
        let saved = #"""
        {"type":"user","uuid":"u1","message":{"content":"Hello"}}
        {"type":"assistant","parentUuid":"u1","uuid":"a1","effort":"low","message":{"model":"sonnet","content":[{"type":"text","text":"Hi!"}]}}

        """#
        try saved.write(to: project.appending(path: id + ".jsonl"), atomically: true, encoding: .utf8)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: id) { sink.yield($0) }
        try await agent.send("/effort high")
        var efforts: [String] = []
        for await event in events {
            if case .conversation(.upsert(let items)) = event, case .slashCommand(let command) = items.first?.content {
                efforts.append(command.text)
            }
            if case .details(let status) = event, let effort = status.setting(.effort)?.current, effort != efforts.last {
                efforts.append(effort)
            }
            if efforts.last == "high" { break }
        }
        await agent.stop()
        // The command comes first, so the change shows below it.
        #expect(efforts == [expected, "/effort high", "high"])
    }

    @Test func typedSessionThroughSubprocess() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def control(kind, payload, error=False):
            message = read()
            assert message["request"]["subtype"] == kind
            if error:
                send(type="control_response", response=dict(subtype="error", request_id=message["request_id"], error=payload))
            else:
                send(type="control_response", response=dict(subtype="success", request_id=message["request_id"], response=payload))
            return message["request"]
        control("initialize", dict(models=[dict(value="sonnet", displayName="Sonnet")],
                commands=[dict(name="local-tool")], current_permission_mode="default"))
        control("get_settings", dict(applied=dict(model="sonnet", effort="low"), settings=dict(alwaysThinkingEnabled=True)))
        assert control("get_usage", dict(session=dict(total_lines_added=1, total_lines_removed=0)))["skip_behaviors"]
        control("set_model", "Unknown model", error=True)
        assert control("set_permission_mode", dict(mode="acceptEdits"))["mode"] == "acceptEdits"
        assert control("apply_flag_settings", {})["settings"]["effortLevel"] == "high"
        content = read()["message"]["content"]
        assert content[0]["source"] == dict(type="base64", media_type="image/png", data="AQID")
        assert content[1] == dict(type="text", text="Describe")
        send(type="user", message=dict(content="Describe"))
        send(type="assistant", message=dict(content=[dict(type="tool_use", name="Agent", id="worker", input=dict(description="Check"))]))
        send(type="user", tool_use_result=dict(agentId="worker-id"), message=dict(content=[
            dict(type="tool_result", tool_use_id="worker", content="Done")]))
        send(type="assistant", message=dict(model="sonnet", usage=dict(input_tokens=10, cache_read_input_tokens=5, output_tokens=2),
            content=[dict(type="tool_use", name="Bash", id="tool", input=dict(command="pwd"))]))
        send(type="control_request", request_id="server", request=dict(subtype="can_use_tool", tool_name="Bash",
            tool_use_id="tool", input=dict(command="pwd")))
        reply = read()["response"]
        assert reply["request_id"] == "server" and reply["response"]["behavior"] == "allow"
        send(type="user", message=dict(content=[dict(type="tool_result", tool_use_id="tool", content="/project")]))
        send(type="result", result="First", duration_ms=200, total_cost_usd=0.05, modelUsage=dict(sonnet=dict(contextWindow=100)))
        assert read()["message"]["content"] == "Second"
        send(type="result", result="Last", duration_ms=300, total_cost_usd=0.10, fast_mode_state="on")
        control("get_usage", dict(session=dict(total_lines_added=10, total_lines_removed=2),
                rate_limits=dict(extra_usage=dict(is_enabled=True, utilization=40, monthly_limit=2000, used_credits=800, currency="USD"))))
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let image = directory.appending(path: "test.png")
        try Data([1, 2, 3]).write(to: image)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        let catalog = try await agent.perform(.commands)
        #expect(catalog.commands?.contains { $0.name == "local-tool" } == true)
        await #expect(throws: RuntimeError.self) { try await agent.perform(.setting(.model, "invalid")) }
        let mode = try await agent.perform(.cycleMode)
        #expect(mode.mode == "acceptEdits")
        _ = try await agent.perform(.setting(.effort, "high"))
        try await agent.submit(.init(text: "Describe", files: [image]))
        try await agent.send("Withdraw")
        _ = try await agent.perform(.discard(["Withdraw"]))
        try await agent.send("Second")
        try await agent.submit(.init(text: "Second", files: [image], clientID: "recall"))
        _ = try await agent.perform(.recallQueued(clientID: "recall"))
        await #expect(throws: RuntimeError.self) { try await agent.perform(.recallQueued(clientID: "recall")) }
        var chat = FlockUpdate.Chat()
        for await event in events {
            chat.receive(event)
            if case .cards(let cards) = event, let card = cards.first {
                #expect(card.itemID == "tool")
                #expect(card.id != "server")
                let approval = AgentAction.respond(card.id, .choose(optionID: "allow"))
                _ = try await agent.perform(approval)
                await #expect(throws: AgentError.self) { try await agent.perform(approval) }
            }
            if case .failure(let message) = event { Issue.record(Comment(rawValue: message)); break }
            if chat.status == "done", chat.details?.linesAdded == 10 { break }
        }
        if let worker = chat.conversation?.subagents.first {
            let child = try await agent.perform(.subagent(worker))
            #expect(child.items == [])
            #expect(child.progress?.toolCount == 0)
        } else { Issue.record("Expected a subagent in the live conversation") }
        await agent.stop()
        #expect(chat.status == "done")
        #expect(chat.conversation?.isComplete == true)
        #expect(chat.details?.contextTokens == 17)
        #expect(chat.details?.contextUsedPercentage == 17)
        #expect(chat.details?.costUSD == 0.1)
        #expect(chat.details?.durationMilliseconds == 500)
        #expect(chat.details?.linesAdded == 10)
        #expect(chat.details?.linesRemoved == 2)
        #expect(chat.details?.fastMode == true)
        #expect(chat.details?.thinkingEnabled == true)
        #expect(chat.details?.spendLimit == SpendLimit(usedPercentage: 40, usedUSD: 8, limitUSD: 20, period: "monthly"))
        #expect(chat.details?.settings.first(where: { $0.id == .effort })?.current == "high")
        #expect(chat.messages.filter { $0.role == "user" }.map(\.text) == ["Describe", "Second"])
        let items = try #require(chat.conversation?.items)
        #expect(items.count { if case .userPrompt = $0.content { true } else { false } } == 2)
        #expect(items.contains { if case let .tool(tool) = $0.content { tool.status == .completed && tool.output == "/project" } else { false } })
        #expect(items.contains { if case let .userPrompt(prompt) = $0.content { prompt.imagePaths == [image.path] } else { false } })
    }
}

extension ClaudeRuntimeTests {
    @Test func rewindWithoutLastSeenPromptRemainsLatestOnly() throws {
        let payload = Data(#"{"rewind":{"_0":"latest"}}"#.utf8)
        let action = try JSONDecoder().decode(AgentAction.self, from: payload)
        guard case .rewind("latest", nil) = action else {
            Issue.record("Expected a latest-only rewind")
            return
        }
    }

    @Test(arguments: [
        ("steer", ["idle", "working", "done"]),
        ("promote", ["idle", "working", "done"]),
        ("unprompted", ["idle", "working", "done", "working", "done"]),
    ])
    func statusFollowsTurnsClaudeStarts(scenario: String, expected: [String]) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys
        scenario = "SCENARIO"
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def reply(message, **fields):
            send(type="control_response", response=dict(subtype="success", request_id=message["request_id"], response=fields))
        def turn():
            send(type="system", subtype="init")
        reply(read())
        read()
        turn()
        if scenario == "unprompted":
            send(type="result", result="First")
        else:
            send(type="assistant", message=dict(content=[dict(type="text", text="Ready")]))
            assert read()["message"]["content"] == "Third"
            if scenario == "steer":
                send(type="result", result="First")
            assert read()["message"]["content"] == "Second"
        if scenario != "promote":
            turn()
        send(type="assistant", message=dict(content=[dict(type="text", text="Final")]))
        send(type="result", result="Final")
        sys.stdin.read()
        """#.replacingOccurrences(of: "SCENARIO", with: scenario)
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        try await agent.send("First")
        if scenario != "unprompted" {
            var queued = PromptSubmission(text: "Second")
            queued.delivery = .queue
            try await agent.submit(queued)
        }
        var statuses: [String] = []
        var sent = false, final = false
        var queues: [[String]] = []
        for await event in events {
            if case .conversation(.queuedPrompts(let prompts)) = event { queues.append(prompts.map(\.text)) }
            if case .failure(let reason) = event { Issue.record(Comment(rawValue: reason)); break }
            if case .message("assistant", let text) = event {
                if text == "Ready", !sent {
                    sent = true
                    var followUp = PromptSubmission(text: "Third")
                    followUp.delivery = .steer
                    try await agent.submit(followUp)
                    if scenario == "promote" { _ = try await agent.perform(.sendNow(nil)) }
                }
                if text == "Final" { final = true }
            }
            if case .status(let status) = event {
                // Every submitted prompt repeats `working`.
                if status != .working || statuses.last != status.rawValue { statuses.append(status.rawValue) }
                if final { break }
            }
        }
        #expect(statuses == expected)
        if scenario != "unprompted" { #expect(queues == [["Second"], []]) }
        await agent.stop()
    }

    @Test func closeWaitsForTheProcessToExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, os, pathlib, signal, sys, time
        def leave(*_):
            time.sleep(0.3)
            pathlib.Path(os.environ["CLAUDE_CONFIG_DIR"], "exited").touch()
            os._exit(0)
        signal.signal(signal.SIGTERM, leave)
        message = json.loads(input())
        print(json.dumps(dict(type="control_response", response=dict(
            subtype="success", request_id=message["request_id"], response={}))), flush=True)
        while True:
            time.sleep(1)
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        try await agent.start(directory: directory.path, resume: nil) { _ in }
        await agent.close()
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "exited").path))
    }

    @Test func controlsTargetTheRunningAgentAndRecordedPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys, uuid
        def read():
            return json.loads(input())
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def control(kind, **fields):
            message = read()
            request = message["request"]
            assert request["subtype"] == kind, request
            send(type="control_response", response=dict(subtype="success", request_id=message["request_id"], response=fields))
            return request
        control("initialize", current_permission_mode="plan")
        assert control("set_permission_mode", mode="auto")["mode"] == "auto"
        for mode in ["bypassPermissions", "default", "bypassPermissions"]:
            assert control("set_permission_mode", mode=mode)["mode"] == mode
        assert control("apply_flag_settings")["settings"]["effortLevel"] is None
        first = read()
        uuid.UUID(first["uuid"])
        send(type="system", subtype="init")
        send(type="assistant", message=dict(content=[dict(type="tool_use", name="Agent", id="worker",
             input=dict(description="Check", run_in_background=True))]))
        send(type="user", tool_use_result=dict(agentId="task-id", status="async_launched"), message=dict(content=[
             dict(type="tool_result", tool_use_id="worker", content="Started")]))
        message = control("send_task_message")
        assert message["task_id"] == "task-id" and message["message"] == "Hello"
        send(type="system", subtype="task_notification", status="completed", task_id="task-id", tool_use_id="worker")
        queued = read()
        assert queued["message"]["content"] == "Queued"
        draft = read()
        assert draft["message"]["content"] == "Draft"
        send(type="result", result="Done")
        assert control("rewind_conversation", rewound=False, reason="state_changed")["target_message_uuid"] == queued["uuid"]
        assert control("rewind_conversation", rewound=False, reason="stale_target")["target_message_uuid"] == queued["uuid"]
        control("rewind_conversation", rewound=False, reason="target_not_found")
        stale = control("rewind_conversation", rewound=False, reason="unseen_later_turn")
        assert stale["last_seen_user_message_uuid"] == queued["uuid"]
        rewind = control("rewind_conversation", rewound=True)
        assert rewind["target_message_uuid"] == queued["uuid"]
        assert rewind["last_seen_user_message_uuid"] == draft["uuid"]
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        let mode = try await agent.perform(.cycleMode)
        #expect(mode.mode == "auto")
        let bypass = try await agent.perform(.cycleMode)
        #expect(bypass.mode == "bypassPermissions")
        let wrapped = try await agent.perform(.cycleMode)
        #expect(wrapped.mode == "default")
        _ = try await agent.perform(.setting(.mode, "bypassPermissions"))
        _ = try await agent.perform(.setting(.effort, "auto"))
        await #expect(throws: RuntimeError.self) { try await agent.perform(.setting(.mode, "unknown")) }
        try await agent.send("First")
        try await agent.send("Queued")
        var chat = FlockUpdate.Chat()
        var sent = false, rewound = false
        for await event in events {
            chat.receive(event)
            if case .failure(let reason) = event { Issue.record(Comment(rawValue: reason)); break }
            if !sent, let worker = chat.conversation?.subagents.first, worker.agentID != nil {
                sent = true
                _ = try await agent.perform(.messageSubagent(worker.id, .init(text: "Hello")))
                _ = try await agent.perform(.sendNow(.init(text: "Draft")))
            }
            if case .status(.done) = event {
                let prompts = chat.conversation?.items.filter { if case .userPrompt = $0.content { true } else { false } } ?? []
                #expect(prompts.count == 3)
                let queued = try #require(prompts.dropFirst().first)
                await #expect(throws: RuntimeError.self) { try await agent.perform(.messageSubagent("worker", .init(text: "Late"))) }
                let latest = try #require(prompts.last)
                let changed = "The conversation changed. Select the message again to rewind."
                let rejected: [(String?, String)] = [
                    (nil, changed),
                    (nil, "Claude Code expected the latest message. Reopen Rewind and check the latest prompt."),
                    (latest.id, "Claude Code can’t rewind to this message. Choose another message."),
                    (queued.id, changed),
                ]
                for (lastSeen, expected) in rejected {
                    do {
                        _ = try await agent.perform(.rewind(queued.id, lastSeenPromptID: lastSeen))
                        Issue.record("Expected Claude Code to reject the rewind")
                    } catch let error as RuntimeError {
                        #expect(error.message == expected)
                    }
                }
                let action = AgentAction.rewind(queued.id, lastSeenPromptID: latest.id)
                let payload = try JSONEncoder().encode(action)
                _ = try await agent.perform(JSONDecoder().decode(AgentAction.self, from: payload))
                #expect(await agent.pendingRewind == queued.id)
            }
            if case .history = event {
                rewound = true
                break
            }
        }
        await agent.stop()
        #expect(sent && rewound)
        #expect(chat.messages.filter { $0.role == "user" }.map(\.text) == ["First"])
        #expect(chat.conversation?.items.count { if case .userPrompt = $0.content { true } else { false } } == 1)
        #expect(chat.details?.settings.first { $0.id == .effort }?.current == "auto")
    }
}

extension ClaudeRuntimeTests {
    @Test(arguments: [
        ("modified", "preview changed"),
        ("different", "preview changed"),
        ("skipped", "skipped linked files"),
        ("rejected", "Files were restored"),
        ("ok", ""),
    ])
    func fileRewindRevalidatesAndReportsPartialFailures(scenario: String, expectedError: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let file = directory.appending(path: "example.txt")
        try "edited".write(to: file, atomically: true, encoding: .utf8)
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, os, sys
        assert os.environ["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"] == "1"
        def control(kind, **fields):
            message = json.loads(input())
            request = message["request"]
            assert request["subtype"] == kind, request
            print(json.dumps(dict(type="control_response", response=dict(subtype="success",
                request_id=message["request_id"], response=fields))), flush=True)
            return request
        control("initialize")
        prompt = json.loads(input())["uuid"]
        print(json.dumps(dict(type="result", result="Done")), flush=True)
        path = os.path.join(os.environ["PWD"], "example.txt")
        def files(dry, **fields):
            request = control("rewind_files", **fields)
            assert request["user_message_id"] == prompt and request["dry_run"] is dry, request
        files(True, canRewind=False, error="No checkpoint.")
        scenario = "SCENARIO"
        files(True, canRewind=True, filesChanged=[path], insertions=1, deletions=0)
        paths = [path, path + ".new"] if scenario == "different" else [path]
        files(True, canRewind=True, filesChanged=paths, insertions=1, deletions=0)
        if scenario not in ["modified", "different"]:
            files(False, canRewind=True, skippedLinks=int(scenario == "skipped"))
            if scenario != "skipped":
                request = control("rewind_conversation", rewound=scenario == "ok", reason="state_changed")
                assert request["target_message_uuid"] == request["last_seen_user_message_uuid"] == prompt
        sys.stdin.read()
        """#.replacingOccurrences(of: "SCENARIO", with: scenario)
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        do {
            try await agent.send("Edit example.txt")
            var chat = FlockUpdate.Chat()
            for await event in events {
                chat.receive(event)
                if case .status(.done) = event { break }
            }
            let prompt = try #require(chat.conversation?.items.first { if case .userPrompt = $0.content { true } else { false } })
            let id = prompt.id
            let show = AgentAction.fileRewindPreview(id, lastSeenPromptID: id)
            await #expect(throws: RuntimeError.self) { try await agent.perform(.fileRewindPreview(id, lastSeenPromptID: "old")) }
            await #expect(throws: RuntimeError.self) { try await agent.perform(show) }
            let update = try await agent.perform(show)
            let preview = try #require(update.fileRewindPreview)
            #expect(preview.files == [file.path])
            #expect(preview.insertions == 1 && preview.deletions == 0)
            if scenario == "modified" {
                try "manual".write(to: file, atomically: true, encoding: .utf8)
            }
            do {
                _ = try await agent.perform(.rewindWithFiles(id, lastSeenPromptID: id, preview: preview))
                #expect(expectedError.isEmpty)
                #expect(await agent.pendingRewind == id)
            } catch let error as RuntimeError {
                #expect(!expectedError.isEmpty && error.message.contains(expectedError))
                #expect(await agent.pendingRewind == nil)
            }
        } catch {
            await agent.stop()
            throw error
        }
        await agent.stop()
    }
}

extension ClaudeRuntimeTests {
    @Test func stopsOnlyRunningClaudeTasksAndSurfacesPartialFailure() async throws {
        #expect(Provider.claude.capabilities.contains([.stopBackgroundShells, .interruptSubagent]))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "claude")
        let fixture = #"""
        #!/usr/bin/python3 -I
        import json, sys
        def send(**fields):
            print(json.dumps(fields), flush=True)
        def accept(message):
            send(type="control_response", response=dict(subtype="success", request_id=message["request_id"], response={}))
        def stop():
            message = json.loads(input())
            assert message["request"]["subtype"] == "stop_task", message
            return message["request"]["task_id"], message
        def stopped(call, task):
            send(type="system", subtype="task_notification", status="stopped", task_id=task, tool_use_id=call)
        accept(json.loads(input()))
        assert json.loads(input())["type"] == "user"
        for call in ["one", "two", "three", "done", "unknown", "worker"]:
            worker = call == "worker"
            send(type="assistant", message=dict(content=[dict(type="tool_use", id=call,
                 name="Agent" if worker else "Bash", input=dict(command=call, description=call, run_in_background=not worker))]))
            if call in ["one", "worker"]:
                send(type="system", subtype="task_started", task_id="task-"+call, tool_use_id=call)
            elif call != "unknown":
                send(type="user", tool_use_result=dict(backgroundTaskId="task-"+call), message=dict(content=[
                     dict(type="tool_result", tool_use_id=call, content="Started")]))
        stopped("done", "task-done")
        send(type="result", result="Ready")
        for call in ["one", "worker"]:
            task, message = stop()
            assert task == "task-"+call, task
            stopped(call, task)
            accept(message)
        requests = dict([stop(), stop()])
        assert set(requests) == {"task-two", "task-three"}, requests
        send(type="control_response", response=dict(subtype="error", request_id=requests["task-two"]["request_id"],
             error="Stop rejected"))
        stopped("three", "task-three")
        accept(requests["task-three"])
        task, message = stop()
        assert task == "task-two"
        accept(message)
        send(type="result", result="Finished")
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let agent = ClaudeRuntime(binary: script.path, environment: ["HOME": directory.path, "CLAUDE_CONFIG_DIR": directory.path])
        let (events, sink) = AsyncStream<AgentEvent>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            sink.finish()
        }
        defer { timeout.cancel() }
        try await agent.start(directory: directory.path, resume: nil) { sink.yield($0) }
        do {
            try await agent.send("Start tasks")
            var chat = FlockUpdate.Chat()
            var attempted = false
            for await event in events {
                chat.receive(event)
                guard case .status(.done) = event else { continue }
                if attempted { break }
                attempted = true
                _ = try await agent.perform(.stopShell("done"))
                _ = try await agent.perform(.stopShell("one"))
                _ = try await agent.perform(.stopSubagent("worker"))
                _ = try await agent.perform(.stopSubagent("worker"))
                do {
                    _ = try await agent.perform(.stopShells)
                    Issue.record("Expected failures for two unavailable shells")
                } catch let error as RuntimeError {
                    #expect(error.message.contains("Stop rejected"))
                    #expect(error.message.contains("task ID"))
                }
                do {
                    _ = try await agent.perform(.stopShell("two"))
                    Issue.record("An acknowledgement alone does not confirm task completion")
                } catch let error as RuntimeError {
                    #expect(error.message.contains("did not confirm"))
                }
            }
            #expect(attempted)
            let conversation = try #require(chat.conversation)
            #expect(conversation.subagents.first?.state == .stopped)
            #expect(conversation.backgroundShells.filter(\.isRunning).map(\.id) == ["two", "unknown"])
        } catch {
            await agent.stop()
            throw error
        }
        await agent.stop()
    }
}
