import AgentKit
@testable import FlockKit
import Foundation
import Synchronization
import Testing

@Suite final class AntigravityRuntimeTests: Sendable {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let events = Mutex<[AgentEvent]>([])

    private func connect(_ resume: String? = nil, fork: SessionFork? = nil, audio: Bool = false,
                         images: Bool = true, directories: [String] = [], role: String? = nil) async throws -> AntigravityRuntime {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "fake-agy")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let folders = String(decoding: try encoder.encode(directories), as: UTF8.self)
        try Self.fixture.replacingOccurrences(of: "AUDIO_ENABLED", with: audio ? "True" : "False")
            .replacingOccurrences(of: "IMAGES_ENABLED", with: images ? "True" : "False")
            .replacingOccurrences(of: "FOLDERS", with: folders)
            .replacingOccurrences(of: "ROLE_ARGS", with: role == nil ? "[]" : #"["--agent", "reviewer"]"#)
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let runtime = AntigravityRuntime(executable: script.path)
        if let role { try await runtime.configureRole(role) }
        try await runtime.configureFolders(directories, newWorktree: false)
        let emit: @Sendable (AgentEvent) -> Void = { event in
            self.events.withLock { $0.append(event) }
        }
        if let fork {
            await runtime.prepareFork(ForkSettings([.init(id: .model, label: "Model", current: "large")]))
            try await runtime.startFork(directory: directory.path, fork: fork, emit: emit)
        } else {
            try await runtime.start(directory: directory.path, resume: resume, emit: emit)
        }
        return runtime
    }

    private func wait(for status: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            if events.withLock({ items in items.contains {
                if case .status(let activity) = $0, activity.rawValue == status { return true }
                return false
            } }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RuntimeError("Missing status: \(status)")
    }

    @Test(arguments: [false, true])
    func queuedPromptsWaitForOutstandingRequestsUnlessPromoted(promote: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect(promote ? "promote" : "queue")
        try await runtime.send("first")
        var queued = PromptSubmission(text: "remove")
        queued.delivery = .queue
        try await runtime.submit(queued)
        _ = try await runtime.perform(.recallQueued(clientID: queued.clientID))
        await #expect(throws: RuntimeError.self) { try await runtime.perform(.recallQueued(clientID: queued.clientID)) }
        for text in ["second", "third"] {
            var next = PromptSubmission(text: text)
            next.delivery = .queue
            try await runtime.submit(next)
        }
        let queues = events.withLock { events in
            events.compactMap { event -> [String]? in
                guard case .conversation(.queuedPrompts(let prompts)) = event else { return nil }
                return prompts.map(\.text)
            }
        }
        #expect(queues.suffix(4) == [["remove"], [], ["second"], ["second", "third"]])
        var draft = PromptSubmission(text: "draft")
        draft.delivery = .steer
        if promote { _ = try await runtime.perform(.sendNow(draft)) }
        else { try await runtime.submit(draft) }
        try await wait(for: "done")
        await runtime.stop()
        let messages = events.withLock { items in items.compactMap { event -> String? in
            if case .message(_, let text) = event { return text }
            return nil
        } }
        if promote { #expect(messages == ["first", "second", "third", "draft", "finished"]) }
        else { #expect(messages == ["first", "draft", "finished", "second", "again", "third"]) }
    }

    @Test func createsStreamsAndAnswers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect()
        #expect(try await runtime.perform(.commands).commands?.map(\.name) == ["compact", "effort"])
        let before = events.withLock { $0.count }
        try await runtime.send("/effort high")
        let feedback = events.withLock { $0.dropFirst(before) }.compactMap { event -> String? in
            switch event {
            case .conversation(.upsert(let items)):
                if case .slashCommand(let command) = items.first?.content { command.text } else { "other item" }
            case .details(let status): status.setting(.effort)?.displayValue
            default: nil
            }
        }
        // The command comes first, so the change shows below it.
        #expect(feedback == ["/effort high", "High"])
        try await runtime.send("hello")
        try await wait(for: "blocked")
        let request = try #require(events.withLock { items in items.compactMap { event -> String? in
            if case .request(let id, "Edit file", ["Allow", "Deny"], _) = event { return id }
            return nil
        }.first })
        await #expect(throws: RuntimeError.self) { try await runtime.answer(id: request, choice: "Unknown") }
        try await runtime.answer(id: request, choice: "Deny")
        try await wait(for: "done")
        await runtime.stop()
        let results = events.withLock { $0 }
        #expect(results.contains { if case .identity("created") = $0 { true } else { false } })
        #expect(results.contains { if case .message("user", "hello") = $0 { true } else { false } })
        #expect(results.contains { if case .message("assistant", "first") = $0 { true } else { false } })
        #expect(results.contains { if case .delta(" second") = $0 { true } else { false } })
        #expect(results.contains { if case .resolved(request) = $0 { true } else { false } })
    }

    @Test func forkLoadsOnlyTheChildAndContinuesThere() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect(fork: SessionFork(sessionID: "source", beforePrompt: nil),
                                        directories: ["/path one", "/path two"], role: "reviewer")
        let identities = events.withLock { items in items.compactMap { event -> String? in
            if case .identity(let id) = event { return id }
            return nil
        } }
        #expect(identities == ["forked"])
        // The settings of the source apply before the first status, so they don't look like changes.
        let models = events.withLock { items in items.compactMap { event -> String? in
            if case .details(let status) = event { return status.setting(.model)?.current }
            return nil
        } }
        #expect(Set(models) == ["large"])
        #expect(events.withLock { items in items.contains {
            if case .history(let rows) = $0 { return rows.map(\.text) == ["one", "two three"] }
            return false
        } })
        try await runtime.send("continue")
        try await wait(for: "blocked")
        await runtime.stop()
    }

    @Test func rejectsMissingAgentRole() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: RuntimeError.self) { try await connect(role: "removed") }
    }

    @Test func rejectsSourceIdentityAndUnsupportedForkPoint() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: RuntimeError.self) {
            try await self.connect(fork: SessionFork(sessionID: "unchanged", beforePrompt: nil))
        }
        await #expect(throws: AgentError.self) {
            try await self.connect(fork: SessionFork(sessionID: "source", beforePrompt: "prompt"))
        }
        #expect(events.withLock { $0.isEmpty })
    }

    @Test func resumesHistoryAndCancels() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect("old")
        let history = events.withLock { items in items.flatMap { event -> [String] in
            if case .history(let rows) = event { return rows.map { $0.role + ":" + $0.text } }
            return []
        } }
        #expect(history == ["user:one", "assistant:two three"])
        events.withLock { $0.removeAll() }
        try await runtime.send("cancel")
        try await wait(for: "blocked")
        try await runtime.interrupt()
        try await wait(for: "idle")
        await runtime.stop()
        #expect(events.withLock { items in items.contains { if case .resolved = $0 { true } else { false } } })
    }

    @Test func replayKeepsAudioWithoutEmbeddingTheRecording() throws {
        var transcript = AntigravityTranscript()
        var chat = FlockUpdate.Chat()
        transcript.consume([
            "sessionUpdate": "user_message_chunk",
            "content": ["type": "audio", "mimeType": "audio/mpeg", "data": "c291bmQ="],
        ], loading: true) { chat.receive($0) }
        transcript.finishReplay { chat.receive($0) }
        guard case let .userPrompt(prompt) = chat.conversation?.items.first?.content else {
            Issue.record("Missing audio prompt")
            return
        }
        #expect(prompt.audio == [.init(path: nil, index: 0)])
        #expect(throws: AgentError.self) { try prompt.restoredAttachments(images: []) }
    }

    @Test func usageTracksContextAcrossCompaction() {
        var details = AntigravityStatus()
        details.usage(["used": 200001, "size": 1000000])
        #expect(details.status.exceeds200kTokens == true)
        details.usage(["used": 200000, "size": 1000000])
        #expect(details.status.exceeds200kTokens == false)
        details.usage(["_meta": ["antigravity": ["exceeds_200k_tokens": true, "workspace": ["project_dir": "/project"]]]])
        #expect(details.status.exceeds200kTokens == true)
        #expect(details.status.projectDirectory == "/project")
    }

    @Test(arguments: [true, false], [true, false])
    func typedSettingsImagesToolsPermissionsAndUsage(supportsAudio: Bool, supportsImages: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect("typed", audio: supportsAudio, images: supportsImages)
        let commands = try await runtime.perform(.commands).commands
        #expect(commands?.map(\.name) == ["compact", "model", "mode", "effort"])
        await #expect(throws: AgentError.self) { try await runtime.perform(.setting(.model, "unknown")) }
        _ = try await runtime.perform(.setting(.model, "large"))
        #expect(try await runtime.perform(.cycleMode).mode == "plan")
        let image = directory.appending(path: "figure.png")
        try Data("sample".utf8).write(to: image)
        let audio = directory.appending(path: "recording.mp3")
        try Data("sound".utf8).write(to: audio)
        try await runtime.submit(.init(text: "inspect", files: [image, audio], clientID: "receipt"))
        try await wait(for: "blocked")
        let card = try #require(events.withLock { items in items.compactMap { event -> AgentRequest? in
            if case let .cards(cards) = event { return cards.first }
            return nil
        }.first })
        guard case .approval(let approval) = card.kind, case .command(let command) = approval.subject else {
            Issue.record("Expected command approval")
            await runtime.stop()
            return
        }
        #expect(command.command == "pwd")
        #expect(approval.options.map(\.role) == [.allowOnce, .deny])
        await #expect(throws: AgentError.self) { try await runtime.perform(.respond(card.id, .choose(optionID: "Allow"))) }
        _ = try await runtime.perform(.respond(card.id, .choose(optionID: "no")))
        try await wait(for: "done")
        await runtime.stop()
        let chat = events.withLock { items in items.reduce(into: FlockUpdate.Chat()) { $0.receive($1) } }
        #expect(chat.details?.contextWindowSize == 2000)
        #expect(chat.details?.contextTokens == 200)
        #expect(chat.details?.contextUsedPercentage == 10)
        #expect(chat.details?.contextRemainingPercentage == 90)
        #expect(chat.details?.projectDirectory == directory.path)
        #expect(chat.details?.agentName == "Planner")
        #expect(chat.details?.vimMode == "INSERT")
        #expect(chat.details?.exceeds200kTokens == false)
        #expect(chat.details?.inputTokens == 90)
        #expect(chat.details?.outputTokens == 110)
        #expect(chat.details?.costUSD == 0.02)
        #expect(chat.details?.rateLimits.first?.usage.usedPercentage == 25)
        #expect(chat.details?.planType == "test")
        #expect(chat.details?.settings.first?.current == "large")
        #expect(chat.cards == [])
        let items = try #require(chat.conversation?.items)
        guard case .userPrompt(let prompt) = items.first?.content else { Issue.record("Missing prompt"); return }
        #expect(prompt.clientID == "receipt")
        #expect(prompt.imagePaths == (supportsImages ? [image.path] : []))
        #expect(prompt.audio?.first?.path == (supportsAudio ? audio.path : nil))
        let paths = [supportsImages ? nil : image.path, supportsAudio ? nil : audio.path].compactMap { $0 }
        #expect(prompt.text == (paths + ["inspect"]).joined(separator: "\n"))
        #expect(items.contains { $0.content == .assistantText("first second") && !$0.isProvisional })
        let tools = items.compactMap { item -> ToolUse? in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
        #expect(tools.count == 1)
        #expect(tools.first?.status == .failed)
        #expect(tools.first?.output == "Denied")
    }

    @Test(arguments: ["malformed", "disconnect"])
    func promptFailureLeavesSessionDisconnected(_ scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect(scenario)
        try await runtime.send("test")
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            if events.withLock({ $0.contains { if case .failure = $0 { true } else { false } } }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await runtime.stop()
        let results = events.withLock { $0 }
        var chat = FlockUpdate.Chat()
        for event in results { chat.receive(event) }
        #expect(chat.status == "disconnected")
        #expect(!results.contains { if case .status(.done) = $0 { true } else { false } })
        let error = try #require(chat.error)
        if scenario == "malformed" {
            #expect(error.contains("Invalid session/prompt response"))
        } else {
            #expect(error.contains("exit 17"))
            #expect(error.contains("session lost"))
            #expect(chat.cards?.isEmpty == true)
            #expect(chat.requests.isEmpty)
        }
    }

    @Test func formRepliesUseTypedAnswers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await connect("form")
        try await runtime.send("format")
        try await wait(for: "blocked")
        let card = try #require(events.withLock { items in items.compactMap { event -> AgentRequest? in
            if case let .cards(cards) = event { return cards.first }
            return nil
        }.first })
        guard case .questions(let questions) = card.kind else {
            Issue.record("Expected questions")
            await runtime.stop()
            return
        }
        #expect(questions.map(\.id) == ["format", "limit"])
        #expect(!card.requiresExplicitAnswer)
        #expect(questions.allSatisfy { $0.formRequired == false })
        _ = try await runtime.perform(.respond(card.id, .answer(["format": ["CSV"], "limit": ["5"]])))
        try await wait(for: "done")
        await runtime.stop()
    }

    @Test func typedQuestionsValidateOptions() throws {
        let form = try #require(ElicitationForm([
            "mode": "form", "message": "Choose", "requestedSchema": [
                "required": ["format"], "properties": [
                    "format": ["type": "string", "enum": ["CSV", "JSON"]],
                    "limit": ["type": "integer"],
                    "features": ["type": "array", "items": ["enum": ["a", "b"]]],
                ],
            ],
        ]))
        #expect(form.questions.filter { $0.formRequired == true }.map(\.id) == ["format"])
        #expect(try form.response(["format": ["CSV"]])["content"]?["limit"] == nil)
        #expect(throws: AgentError.self) { try form.response(["format": ["xml"]]) }
        #expect(throws: AgentError.self) { try form.response(["format": ["JSON"], "limit": ["lots"]]) }
        let result = try form.response(["format": ["CSV"], "limit": ["10"], "features": ["a", "b"]])
        #expect(result["action"]?.stringValue == "accept")
        #expect(result["content"]?["features"]?.arrayValue == ["a", "b"])
        #expect(result["content"]?["limit"]?.intValue == 10)
    }

    @Test func refusesMissingSessionAndReportsLogin() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: SignedOutError.self) { try await connect("signed-out") }
    }

    private static let fixture = #"""
    #!/usr/bin/python3 -I
    import json, sys
    def read():
        return json.loads(sys.stdin.readline())
    def send(**fields):
        print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
    def chunk(role, text):
        send(method="session/update", params={"sessionId": sid, "update": {
            "sessionUpdate": role + "_message_chunk", "content": {"type": "text", "text": text}}})
    if sys.argv[1:] == ["agents"]:
        print("reviewer")
        sys.exit(0)
    assert sys.argv[1:] == ["acp"] + ROLE_ARGS + [arg for path in FOLDERS for arg in ("--add-dir", path)]
    hello = read()
    assert hello["method"] == "initialize"
    send(id=hello["id"], result={"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"fork": {}}, "promptCapabilities": {"image": IMAGES_ENABLED, "audio": AUDIO_ENABLED}}})
    setup = read()
    sid = setup["params"].get("sessionId", "created")
    if setup["method"] == "session/fork":
        assert sid in ("source", "unchanged")
        send(id=setup["id"], result={"sessionId": "forked" if sid == "source" else sid})
        sys.stdin.readline()
        sys.exit(0)
    if sid == "signed-out":
        send(id=setup["id"], error={"code": -32000, "message": "Authentication required"})
        sys.exit(0)
    def update(event, **fields):
        send(method="session/update", params={"sessionId": sid, "update": dict(sessionUpdate=event, **fields)})
    if sid in ("malformed", "disconnect"):
        send(id=setup["id"], result={})
        prompt = read()
        if sid == "malformed":
            send(id=prompt["id"])
            sys.stdin.readline()
        else:
            for i in range(2):
                send(id="approval-"+str(i), method="session/request_permission", params={
                    "sessionId": sid, "toolCall": {"title": "Edit file"},
                    "options": [{"optionId":"allow", "name":"Allow", "kind":"allow_once"}]})
            print("session lost", file=sys.stderr)
        sys.exit(17)
    if sid in ("queue", "promote"):
        send(id=setup["id"], result={})
        def prompt_id(text):
            packet = read()
            assert packet["method"] == "session/prompt"
            assert packet["params"]["prompt"][0]["text"] == text
            return packet["id"]
        def finish(id):
            send(id=id, result={"stopReason": "end_turn"})
        first = prompt_id("first")
        if sid == "promote":
            others = [prompt_id(text) for text in ["second", "third", "draft"]]
            chunk("agent", "finished")
            for id in others:
                finish(id)
            finish(first)
        else:
            draft = prompt_id("draft")
            finish(first)
            chunk("agent", "finished")
            finish(draft)
            second = prompt_id("second")
            chunk("agent", "again")
            finish(second)
            finish(prompt_id("third"))
        sys.stdin.readline()
        sys.exit(0)
    if sid == "form":
        send(id=setup["id"], result={})
        prompt = read()
        send(id="ask", method="elicitation/create", params={
            "sessionId": sid, "mode": "form", "message": "Choose", "requestedSchema": {
                "type":"object", "properties":{"format":{"type":"string", "enum":["CSV","JSON"]}, "limit":{"type":"integer"}}}})
        answer = read()
        assert answer["id"] == "ask" and answer["result"] == {"action":"accept", "content":{"format":"CSV", "limit":5}}
        send(id=prompt["id"], result={"stopReason":"end_turn"})
        sys.stdin.readline()
        sys.exit(0)
    if sid == "typed":
        update("available_commands_update", availableCommands=[{"name": "compact", "description": "Compact"}])
        send(id=setup["id"], result={"configOptions": [
            {"id":"model", "currentValue":"small", "options":[{"group":"chat", "options":[{"value":"large","name":"Large"}]}]},
            {"id":"mode", "currentValue":"default", "options":[{"value":"default"}, {"value":"plan"}]},
            {"id":"thought_level", "currentValue":"h", "options":[{"name":"High","value":"h"}]}]})
        for key, value in [("model", "large"), ("mode", "plan")]:
            req = read()
            assert req["params"] == {"configId": key, "sessionId": sid, "value": value}
            send(id=req["id"], result={})
    elif sid in ("old", "forked"):
        assert setup["method"] == "session/load"
        chunk("user", "one")
        chunk("agent", "two")
        chunk("agent", " three")
        if sid == "forked":
            send(id=setup["id"], result={"configOptions": [
                {"id":"model", "currentValue":"small", "options":[{"value":"large", "name":"Large"}]}]})
            setting = read()
            assert setting["method"] == "session/set_config_option"
            assert setting["params"] == {"configId":"model", "sessionId":"forked", "value":"large"}
            send(id=setting["id"], result={})
        else:
            send(id=setup["id"], result={})
    else:
        assert setup["method"] == "session/new"
        update("available_commands_update", availableCommands=[{"name": "compact"}])
        send(id=setup["id"], result={"sessionId": sid, "configOptions": [
            {"id": "thought_level", "options": [{"name": "High", "value": "h"}]}]})
        change = read()
        assert change["method"] == "session/set_config_option"
        assert change["params"] == {"configId": "thought_level", "sessionId": sid, "value": "h"}
        send(id=change["id"], result={})
    prompt = read()
    assert prompt["method"] == "session/prompt"
    assert prompt["params"]["sessionId"] == sid
    chunk("agent", "first")
    chunk("agent", " second")
    tool = {"title": "Edit file"}
    if sid == "typed":
        blocks = prompt["params"]["prompt"]
        expected = []
        if IMAGES_ENABLED:
            expected.append({"type":"image", "mimeType":"image/png", "data":"c2FtcGxl"})
        if AUDIO_ENABLED:
            expected.append({"type":"audio", "mimeType":"audio/mpeg", "data":"c291bmQ="})
        assert blocks[0]["type"] == "text" and blocks[1:] == expected
        update("usage_update", used=200, size=2000, cost={"amount":0.02, "currency":"USD"},
               _meta={"antigravity":{"agent":{"name":"Planner"}, "vim":{"mode":"INSERT"}, "tier":"test", "quota":{"test-weekly":{"remaining_fraction":0.75}}}})
        tool = {"title":"Execute", "kind":"execute", "toolCallId":"t", "rawInput":{"command":"pwd"}}
        update("tool_call", **tool)
    send(id="approval", method="session/request_permission", params={
        "sessionId": sid, "toolCall": tool,
        "options": [{"optionId": "ok", "name": "Allow", "kind":"allow_once"}, {"optionId": "no", "name": "Deny", "kind":"reject_once"}]})
    if sid == "old":
        assert read()["method"] == "session/cancel"
        decision = {"outcome": "cancelled"}
    else:
        decision = {"outcome": "selected", "optionId": "no"}
    answer = read()
    assert answer["id"] == "approval" and answer["result"]["outcome"] == decision
    if sid == "typed":
        update("tool_call_update", toolCallId="t", status="failed", content=[{"type":"content", "content":{"type":"text","text":"Denied"}}])
    send(id=prompt["id"], result={"stopReason": "cancelled" if sid == "old" else "end_turn", "usage":{"inputTokens":90,"outputTokens":110}})
    sys.stdin.readline()
    """#
}
