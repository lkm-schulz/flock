import AgentKit
@testable import FlockKit
import Foundation
import HerdrKit
import Testing

struct ClaudeRuntimeTests {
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
        assert sys.argv[sys.argv.index("--model") + 1] == "sonnet"
        assert sys.argv[sys.argv.index("--effort") + 1] == "high"
        if "--resume" in sys.argv:
            assert "--fork-session" in sys.argv
            assert pathlib.Path(sys.argv[sys.argv.index("--resume") + 1]).stem == session
        assert json.loads(input())["request_id"] == "init"
        print('{"type":"control_response","response":{"subtype":"success","request_id":"init"}}', flush=True)
        sys.stdin.read()
        """#
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let expected = before == "first" ? [] : before == "second" ? ["one", "ok"] : ["one", "ok", "two"]
        var resume: String?
        for _ in 0..<2 {
            let agent = ClaudeRuntime(binary: script.path, environment: ["CLAUDE_CONFIG_DIR": directory.path])
            let (events, sink) = AsyncStream<AgentEvent>.makeStream()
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
        ack("initialize")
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
        await #expect(throws: RuntimeError.self) { try await agent.perform(.sendNow(.init(text: "Unsupported"))) }
        var chat = FlockUpdate.Chat()
        var session: String?
        var completed = 0
        for await event in events {
            chat.receive(event)
            if case .identity(let value) = event { session = value }
            if case .conversation(.title("Generated")) = event {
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
                if completed == 4 { break }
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
        #expect(completed == 4)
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

    @Test func statusTracksWorktreeAndAccountChanges() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let nested = root.appending(path: "child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "gitdir: /example/.git/worktrees/topic".write(to: root.appending(path: ".git"), atomically: true, encoding: .utf8)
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
        send(type="system", subtype="init", capabilities=["interrupt_send_now_v1"])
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
        assert control("interrupt")["send_now"] is True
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
