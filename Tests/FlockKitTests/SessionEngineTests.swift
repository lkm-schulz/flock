import AgentKit
@testable import FlockKit
import Foundation
import Testing

private actor TestAgent: AgentRuntime {
    var forks: [SessionFork] = []

    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) -> ForkedSession {
        forks.append(fork)
        let id = fork.sessionID == "duplicate" ? fork.sessionID : "child"
        emit(.identity(id))
        emit(.status(.idle))
        return ForkedSession(id: id, hasHistory: fork.beforePrompt != "first")
    }

    var resumes: [String?] = []
    var renames: [String] = []

    func renameSession(to name: String) async throws -> Bool {
        if name == "Rejected" { throw RuntimeError("Rename failed") }
        renames.append(name)
        return name != "Local"
    }

    var compactions = 0
    private var rejectCompaction = false
    func rejectNextCompaction() { rejectCompaction = true }
    var prompts: [String] = []
    var rewinds: [String] = []
    private var atInterrupt: [ConversationItem] = []
    func finishOnInterrupt(_ items: [ConversationItem]) { atInterrupt = items }
    var sink: (@Sendable (AgentEvent) -> Void)?

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) {
        resumes.append(resume)
        sink = emit
        emit(.identity(resume ?? "agent-session"))
        emit(.status(.idle))
    }

    func submit(_ prompt: PromptSubmission) throws {
        let text = prompt.text
        if text == "reject" { throw RuntimeError("Rejected") }
        prompts.append(text)
        sink?(.message(role: "user", text: text))
        sink?(.request(id: "confirm", prompt: "Continue?", choices: ["Yes", "No"]))
    }

    func perform(_ action: AgentAction) throws -> FlockUpdate {
        if case let .rewind(id, _) = action {
            rewinds.append(id)
            return FlockUpdate()
        }
        if case .compact = action {
            compactions += 1
            if rejectCompaction {
                rejectCompaction = false
                throw RuntimeError("Compaction rejected")
            }
            sink?(.status(.working))
            sink?(.status(.done))
            return FlockUpdate()
        }
        guard case let .sendNow(prompt) = action else { throw AgentError.unsupported("Session action") }
        if let prompt { try submit(prompt) }
        return FlockUpdate()
    }

    func publish(_ events: [AgentEvent]) {
        for event in events { sink?(event) }
    }

    func interrupt() {
        if !atInterrupt.isEmpty { sink?(.conversation(.upsert(atInterrupt))) }
        sink?(.status(.idle))
    }

    func answer(id: String, choice: String) {
        sink?(.resolved(id))
        sink?(.message(role: "assistant", text: "Answer"))
        sink?(.delta(": " + choice))
        sink?(.status(.done))
    }

    func stop() { sink?(.failure("Stopped")) }
}

struct SessionEngineTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: RecoveryFile<Catalog> { RecoveryFile(url: directory.appending(path: "state.json")) }

    private func wait(_ engine: SessionEngine, _ id: String, _ status: String) async throws -> FlockUpdate.Chat {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let result = try await engine.perform(.chat(session: id, revision: nil))
            if let chat = result.chat, chat.status == status { return chat }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw RuntimeError("No transition to \(status)")
    }

    @Test func updateDefersForBlockedSessionUntilExplicitlyForced() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = directory.deletingLastPathComponent().path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "Check"))
        _ = try await wait(engine, id, "blocked")
        let normal = try #require(try await engine.perform(.reserveUpdate(force: false)).serviceUpdate)
        #expect(normal.reservation == nil)
        #expect(normal.blockers.count == 1)
        #expect(normal.blockers.first?.contains("Review") == true)
        let forced = try #require(try await engine.perform(.reserveUpdate(force: true)).serviceUpdate)
        #expect(forced.blockers == normal.blockers)
        let token = try #require(forced.reservation)
        let answer = FlockCommand.answer(session: id, id: "confirm", choice: "Yes")
        await #expect(throws: (any Error).self) { try await engine.perform(answer) }
        _ = try await engine.perform(.cancelUpdate(token))
        _ = try await engine.perform(answer)
        _ = try await wait(engine, id, "done")
        #expect(try await engine.perform(.reserveUpdate(force: false)).serviceUpdate?.reservation != nil)
    }

    @Test func forcedUpdateCannotRaceAnInFlightCommand() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let engine = SessionEngine(file: file, legacyReader: {
            started.continuation.finish()
            for await _ in resume.stream {}
            return []
        }) { _ in TestAgent() }
        let folder = directory.deletingLastPathComponent().path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let creation = Task {
            try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                             directory: folder, resume: "prior"))
        }
        defer { resume.continuation.finish() }
        for await _ in started.stream {}
        let update = try #require(try await engine.perform(.reserveUpdate(force: true)).serviceUpdate)
        #expect(update.reservation == nil)
        #expect(!update.blockers.isEmpty)
        resume.continuation.finish()
        let session = try #require(try await creation.value.selected)
        _ = try await wait(engine, session, "idle")
    }

    @Test func abandonedUpdateReleasesSessionCommands() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file, reservationLifetime: .zero) { _ in TestAgent() }
        let first = try #require(try await engine.perform(.reserveUpdate(force: false)).serviceUpdate?.reservation)
        let next = try #require(try await engine.perform(.reserveUpdate(force: false)).serviceUpdate?.reservation)
        #expect(first != next)
        let folder = directory.deletingLastPathComponent().path
        #expect(try await engine.perform(.workspace(name: "Project", directory: folder)).selected != nil)
    }

    @Test func updateRequiresKnownIdleActivityAndEmptyQueue() {
        var runtime = RuntimeSession()
        #expect(runtime.updateBlocker != nil)
        runtime.apply(.status(.idle), previousStatus: "connecting")
        #expect(runtime.updateBlocker == nil)
        runtime.apply(.conversation(.queuedPrompts([QueuedPrompt(id: "queued", text: "Check")])), previousStatus: "idle")
        #expect(runtime.updateBlocker != nil)
        runtime.apply(.conversation(.queuedPrompts([])), previousStatus: "idle")
        #expect(runtime.updateBlocker == nil)
        runtime.apply(.failure("Disconnected"), previousStatus: "idle")
        #expect(runtime.updateBlocker != nil)
    }

    @Test func terminalRefreshReportsOnlyStatusChanges() {
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Flock/project", name: "Project", sessions: [
            .init(id: "Flock/shell", name: "Shell", directory: nil, provider: nil, terminalID: "shell", status: "live"),
            .init(id: "Flock/agent", name: "Agent", directory: nil, provider: "codex", terminalID: "", status: "working"),
        ])]
        let unchanged = catalog.refreshTerminalStatuses(live: ["shell"])
        #expect(!unchanged)
        let disconnected = catalog.refreshTerminalStatuses(live: [])
        #expect(disconnected)
        #expect(catalog.session("Flock/shell")?.status == "disconnected")
        #expect(catalog.session("Flock/agent")?.status == "working")
        let restored = catalog.refreshTerminalStatuses(live: ["shell"])
        #expect(restored)
        #expect(catalog.session("Flock/shell")?.status == "live")
    }

    @Test func readHistoryDoesNotSuppressExplicitTurnCompletion() {
        var session = RuntimeSession(historySeen: true)
        session.apply(.idleWithHistory, previousStatus: "idle")
        #expect(session.chat.status == "idle")
        session.apply(.status(.done), previousStatus: "idle")
        #expect(session.chat.status == "done")
    }

    @Test func openingNewDirectoryAppendsWorkspace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let project = directory.appending(path: "Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let first = try await engine.perform(.openWorkspace(directory: directory.path))
        let second = try await engine.perform(.openWorkspace(directory: project.path))
        let ids = [try #require(first.selected), try #require(second.selected)]
        #expect(second.catalog?.openWorkspaces.map(\.id) == ids)
        #expect(try file.load()?.openWorkspaces.map(\.id) == ids)
    }

    @Test func openingAndCreatingReuseWorkspace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let project = directory.appending(path: "Project")
        let link = directory.appending(path: "Alias")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
        let created = try await engine.perform(.openWorkspace(directory: project.path))
        let space = try #require(created.catalog?.openWorkspaces.first)
        #expect(created.selected == space.id)
        #expect(space.name == "Project")
        #expect(space.directory == project.path)
        #expect(space.sessions.isEmpty)

        _ = try await engine.perform(.setClosed(workspace: space.id, closed: true))
        let reopened = try await engine.perform(.openWorkspace(directory: link.path))
        #expect(reopened.selected == space.id)
        #expect(reopened.catalog?.openWorkspaces.map(\.id) == [space.id])

        let duplicate = try await engine.perform(.workspace(name: "Other", directory: link.path))
        #expect(duplicate.selected == space.id)
        #expect(duplicate.catalog?.workspaces.map(\.name) == ["Project"])
        _ = try await engine.perform(.setClosed(workspace: space.id, closed: true))
        let restored = try await engine.perform(.workspace(name: "Other", directory: project.path))
        #expect(restored.selected == space.id)
        #expect(restored.catalog?.openWorkspaces.map(\.name) == ["Project"])
    }

    @Test func existingDuplicatesPreferOpenWorkspace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = FileManager.default.temporaryDirectory.path
        var catalog = Catalog()
        catalog.workspaces = [
            .init(id: "Flock/closed", name: "Closed", sessions: [], directory: folder, closed: true),
            .init(id: "Flock/open", name: "Open", sessions: [], directory: folder),
        ]
        try file.save(catalog)
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        try await engine.restore()
        let reused = try await engine.perform(.openWorkspace(directory: folder))
        #expect(reused.selected == "Flock/open")
        #expect(reused.catalog?.openWorkspaces.map(\.id) == ["Flock/open"])
    }

    @Test func openingWorkspaceRequiresExistingAbsoluteDirectory() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        for path in [".", directory.appending(path: "missing").path, #filePath] {
            await #expect(throws: RuntimeError.self) { try await engine.perform(.openWorkspace(directory: path)) }
        }
    }

    @Test func stopPreservesUnreadableCatalog() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "state.json")
        let invalid = Data("invalid".utf8)
        try invalid.write(to: url)
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        await #expect(throws: DecodingError.self) { try await engine.restore() }
        #expect(await engine.menuActivity.error != nil)
        try await engine.savePendingChanges()
        #expect(try Data(contentsOf: url) == invalid)
        try FileManager.default.removeItem(at: url)
        try await engine.restore()
        #expect(await engine.menuActivity.error == nil)
    }

    @Test(arguments: [false, true])
    func retryFailedSessionSave(onTerminalRefresh: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = directory.deletingLastPathComponent().path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let url = directory.appending(path: "state.json")
        let original = try Data(contentsOf: url)
        try Data(#"{"version":999}"#.utf8).write(to: url)
        await agent.publish([.identity("new-session"), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(await engine.menuActivity.error != nil)
        await #expect(throws: (any Error).self) { try await engine.savePendingChanges() }
        await #expect(throws: (any Error).self) { try await engine.perform(.reserveUpdate(force: true)) }
        try original.write(to: url)
        if onTerminalRefresh {
            try await engine.refreshTerminals(live: [])
        } else {
            try await engine.savePendingChanges()
        }
        #expect(await engine.menuActivity.error == nil)
        #expect(try file.load()?.session(id)?.sessionID == "new-session")
    }

    @Test(.timeLimit(.minutes(1))) func menuTracksActivityWithoutWindowRefreshes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        var changes = await engine.activityChanges.makeAsyncIterator()
        func nextActivity(matching matches: (MenuActivity) -> Bool) async throws -> MenuActivity {
            while await changes.next() != nil {
                let activity = await engine.menuActivity
                if matches(activity) { return activity }
            }
            throw RuntimeError("Activity stream ended")
        }
        let folder = directory.deletingLastPathComponent().path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        #expect(await engine.menuActivity.indicator == .idle)
        _ = try await engine.perform(.submit(session: id, prompt: PromptSubmission(text: "test")))
        let blocked = try await nextActivity { !$0.waiting.isEmpty }
        #expect(blocked.activeCount == 1)
        #expect(blocked.waiting.first?.workspace == "Project")
        #expect(blocked.waiting.first?.id == id)
        await agent.publish([.resolved("confirm"), .status(.working)])
        let running = try await nextActivity { !$0.working.isEmpty }
        #expect(running.indicator == .working)
        #expect(running.waiting.isEmpty)
        #expect(blocked.waiting.map(\.activity) == [.waitingOnUser])
        #expect(running.working.map(\.id) == [id])
        #expect(running.working.map(\.activity) == [.working])
        await agent.publish([.status(.done)])
        let finished = try await nextActivity { $0.indicator == .done }
        #expect(finished.activeCount == 0)
        #expect(finished.done.map(\.id) == [id])
        #expect(finished.done.map(\.activity) == [.done])
        _ = try await engine.perform(.seen(id))
        _ = try await nextActivity { $0.indicator == .idle }
    }

    @Test(arguments: ["claude", "codex", "stream", "reasoning", "late", "other", "completed", "partial"])
    func escapeRewindsOnlyAnUnansweredInterruptedPrompt(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let provider: Provider = scenario == "claude" ? .claude : .codex
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: provider,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let prompt = PromptSubmission(text: scenario == "codex" ? "/tmp/file summarize" : "hello")
        _ = try await engine.perform(.submit(session: id, prompt: prompt))
        _ = try await wait(engine, id, "blocked")
        let user = UserPrompt(parts: [.typed(prompt.text)], clientID: scenario == "other" ? "other" : prompt.clientID)
        var items = [ConversationItem(id: "prompt", content: .userPrompt(user))]
        let reply = ConversationItem(id: "reply", content: .assistantText("Hi"), isProvisional: true)
        if scenario == "stream" { items.append(reply) }
        if scenario == "reasoning" { items.append(.init(id: "thinking", content: .reasoning(.init(durationMilliseconds: 1)))) }
        await agent.publish([.resolved("confirm"), .conversation(.reset(items, isComplete: true)), .status(.working)])
        _ = try await wait(engine, id, "working")
        let end: ConversationItem.Content = provider == .claude
            ? .notice(.init(kind: .interrupted, text: "Interrupted"))
            : .turnEnded(.init(outcome: scenario == "completed" ? .completed : .interrupted, durationMilliseconds: 1))
        if scenario == "partial" { await agent.publish([.outputStarted]) }
        await agent.finishOnInterrupt((scenario == "late" ? [reply] : []) + [.init(id: "end", content: end)])
        let result = try await engine.perform(.interruptAndWithdraw(session: id, clientID: prompt.clientID))
        let expected = ["claude", "codex"].contains(scenario)
        #expect((result.withdrawn == true) == expected)
        #expect(await agent.rewinds == (expected ? ["prompt"] : []))
        _ = try await wait(engine, id, "idle")
    }

    @Test func manualUnreadSurvivesRestoreAndClearsOnReadOrNewWork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        let idle = try await wait(engine, id, "idle")
        let unread = try await engine.perform(.unseen(id))
        #expect(unread.catalog?.session(id)?.manuallyUnread == true)
        let changed = try await engine.perform(.chat(session: id, revision: idle.revision))
        #expect(changed.chat?.status == "done")

        let restored = SessionEngine(file: file) { _ in TestAgent() }
        try await restored.restore()
        _ = try await wait(restored, id, "done")
        #expect(try await restored.perform(.replyPreview(id)).replyPreview == nil)
        let read = try await restored.perform(.seen(id))
        #expect(read.catalog?.session(id)?.manuallyUnread == nil)
        _ = try await wait(restored, id, "idle")
        _ = try await restored.perform(.unseen(id))
        await #expect(throws: RuntimeError.self) { try await restored.perform(.send(session: id, text: "reject")) }
        #expect(try await restored.snapshot().session(id)?.manuallyUnread == true)
        _ = try await restored.perform(.send(session: id, text: "question"))
        _ = try await wait(restored, id, "blocked")
        let blocked = try await restored.perform(.unseen(id))
        #expect(blocked.catalog?.session(id)?.status == "blocked")
        #expect(blocked.catalog?.session(id)?.manuallyUnread == nil)
    }

    @Test func readCodexHistoryStaysReadAfterRestore() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        _ = try await engine.perform(.seen(id))

        let resumed = TestAgent()
        let restored = SessionEngine(file: file) { _ in resumed }
        try await restored.restore()
        _ = try await wait(restored, id, "idle")
        await resumed.publish([.conversation(.reset([.init(id: "reply", content: .assistantText("Read"))],
                                                    isComplete: true)), .idleWithHistory, .identity("synced")])
        let deadline = ContinuousClock.now + .seconds(3)
        while try await restored.snapshot().session(id)?.sessionID != "synced" {
            guard ContinuousClock.now < deadline else { throw RuntimeError("History did not arrive") }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await restored.menuActivity.indicator == .idle)
        await resumed.publish([.status(.working), .idleWithHistory])
        _ = try await wait(restored, id, "done")
        #expect(await restored.menuActivity.indicator == .done)
    }

    @Test func previewsOnlyTheCompletedReplyOfNewWork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        await agent.publish([.status(.connecting), .conversation(.reset([
            .init(id: "old", content: .assistantText("Restored reply")),
            .init(id: "old-end", content: .turnEnded(.init())),
        ], isComplete: true)), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.perform(.replyPreview(id)).replyPreview == nil)
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        await agent.publish([.conversation(.upsert([
            .init(id: "progress", content: .assistantText("Checking")),
            .init(id: "answer", content: .assistantText("**Fixed**   `build`.\n\n[Tests](https://example.com) passed."),
                  isFinalAnswer: true),
            .init(id: "late", content: .assistantText("Other activity")),
            .init(id: "end", content: .turnEnded(.init())),
        ])), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.perform(.replyPreview(id)).replyPreview == "Fixed build. Tests passed.")
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        #expect(try await engine.perform(.replyPreview(id)).replyPreview == nil)
        await agent.publish([.status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.perform(.replyPreview(id)).replyPreview == nil)
    }

    @Test func previewStopsAtTurnBoundariesAndSkipsIncompleteReplies() {
        let reply = ConversationItem(id: "reply", content: .assistantText(String(repeating: "🍏", count: 260)))
        let end = ConversationItem(id: "end", content: .turnEnded(.init()))
        let plan = ConversationItem(id: "plan", content: .plan("**Plan**"))
        let intro = ConversationItem(id: "intro", content: .assistantText("Next steps"))
        #expect(Conversation(items: [plan, end]).replyPreview == "Plan")
        #expect(Conversation(items: [intro, plan, end]).replyPreview == "Next steps Plan")
        let previous = [reply, end]
        #expect(Conversation(items: previous).replyPreview == String(repeating: "🍏", count: 239) + "…")
        let empty = ConversationItem(id: "empty", content: .turnEnded(.init()))
        let partial = ConversationItem(id: "partial", content: .assistantText("Draft"), isProvisional: true)
        let failed = ConversationItem(id: "failed", content: .turnEnded(.init(outcome: .failed)))
        for items in [[reply], previous + [empty], previous + [partial, empty], [reply, failed]] {
            #expect(Conversation(items: items).replyPreview == nil)
        }
    }

    @Test func idleCompactionRequiresContinuousIdleAndANewPromptToRepeat() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        var policy = IdleCompaction()
        policy.enabled = true
        policy.minutes = 2
        policy.percent = 60
        var details = SessionStatus()
        details.contextWindowSize = 150_000
        details.contextTokens = 90_000
        _ = try await engine.perform(.send(session: id, text: "first"))
        _ = try await wait(engine, id, "blocked")
        await agent.publish([.details(details)])
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(300))
        #expect(await agent.compactions == 0)
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(90))
        #expect(await agent.compactions == 0)
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(120))
        #expect(await agent.compactions == 1)
        await agent.publish([.status(.idle)])
        _ = try await wait(engine, id, "idle")
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(600))
        #expect(await agent.compactions == 1)

        await agent.publish([.conversation(.compacting(.init(trigger: nil, started: Date()))), .status(.working)])
        let progress = try await wait(engine, id, "working")
        #expect(progress.conversation?.compacting?.trigger == .auto)
        _ = try await engine.perform(.send(session: id, text: "second"))
        _ = try await wait(engine, id, "blocked")
        var boundary = ConversationItem(id: "idle", timestamp: Date(), content: .compaction(summary: nil))
        await agent.publish([.details(details), .conversation(.compacting(nil)), .conversation(.upsert([boundary]))])
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        let completed = try await wait(engine, id, "done")
        #expect(completed.conversation?.items.last?.content == .compaction(summary: nil, whileIdle: true))
        boundary.content = .compaction(summary: "Summary")
        let manual = ConversationItem(id: "manual", timestamp: Date(), content: .compaction(summary: nil))
        await agent.publish([.conversation(.reset([boundary, manual], isComplete: true)), .status(.idle)])
        let restored = try await wait(engine, id, "idle")
        #expect(restored.conversation?.items.map(\.content) == [
            .compaction(summary: "Summary", whileIdle: true), manual.content
        ])
        let limit = ConversationItem(id: "limit", timestamp: Date(), content: .compaction(summary: nil))
        await agent.publish([
            .conversation(.compacting(.init(trigger: .auto, started: Date()))),
            .conversation(.compacting(nil)), .conversation(.upsert([limit])), .status(.done)
        ])
        let afterLimit = try await wait(engine, id, "done")
        #expect(afterLimit.conversation?.items.last == limit)
        policy.absolute = true
        policy.tokens = 90_001
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(120))
        #expect(await agent.compactions == 1)
        _ = try await engine.perform(.seen(id))
        _ = try await engine.perform(.unseen(id))
        policy.tokens = 90_000
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(120))
        #expect(await agent.compactions == 2)
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        await agent.publish([.conversation(.compacting(nil)), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.snapshot().session(id)?.manuallyUnread == true)
    }

    @Test func manualActionsAndRejectionSuppressFurtherAttempts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        var policy = IdleCompaction()
        policy.enabled = true
        policy.minutes = 10
        policy.absolute = true
        var details = SessionStatus()
        details.contextTokens = policy.tokens
        await agent.publish([.details(details)])
        func turn() async throws {
            _ = try await engine.perform(.send(session: id, text: "review"))
            _ = try await wait(engine, id, "blocked")
            _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
            _ = try await wait(engine, id, "done")
        }
        try await turn()
        _ = try await engine.perform(.action(session: id, action: .compact))
        await agent.publish([.status(.idle)])
        _ = try await wait(engine, id, "idle")
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(600))
        #expect(await agent.compactions == 1)
        try await turn()
        _ = try await engine.perform(.action(session: id, action: .rewind("prompt")))
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(600))
        #expect(await agent.compactions == 1)
        try await turn()
        await agent.rejectNextCompaction()
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(600))
        await engine.compactIdleSessions(using: policy, now: .now + .seconds(900))
        #expect(await agent.compactions == 2)
        let chat = try await wait(engine, id, "done")
        guard case .notice(let notice) = chat.conversation?.items.last?.content else {
            Issue.record("Missing compaction failure")
            return
        }
        #expect(notice.text.contains("Compaction rejected"))
    }

    @Test func appOnlyUpgradeSharesDurationWithoutChangingSavedMinutes() throws {
        let domain = "flock.test." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: domain))
        defer { store.removePersistentDomain(forName: domain) }
        IdleCompaction.initializeDuration(in: store)
        #expect(store.integer(forKey: IdleCompaction.Key.minutes) == IdleCompaction().minutes)
        store.set(5, forKey: IdleCompaction.Key.minutes)
        IdleCompaction.initializeDuration(in: store)
        #expect(store.integer(forKey: IdleCompaction.Key.minutes) == 5)
    }

    @Test func contextSizePreservesIndividualTokens() {
        let unit = IdleCompaction.Unit.thousands
        #expect(unit.display(150_500) == 150.5)
        for tokens in [1, 999, 1_000, 150_001, 150_500] {
            #expect(unit.count(unit.display(tokens), in: 1...Int.max) == tokens)
        }
        #expect(unit.count(0, in: 1...Int.max) == nil)
        #expect(unit.count(0.0001, in: 1...Int.max) == nil)
        #expect(IdleCompaction.Unit.whole.count(101, in: 1...100) == nil)
    }

    @Test func idleCompactionRequiresTheSelectedMetric() {
        var details = SessionStatus()
        details.contextTokens = 120_000
        var policy = IdleCompaction()
        policy.absolute = true
        #expect(!policy.reached(details))
        policy.enabled = true
        #expect(policy.reached(details))
        policy.absolute = false
        #expect(!policy.reached(details))
        details.contextUsedPercentage = 80
        #expect(!policy.reached(details))
        policy.percent = 29
        details.contextWindowSize = 200_000
        details.contextTokens = 57_999
        #expect(!policy.reached(details))
        details.contextTokens = 58_000
        #expect(policy.reached(details))
        policy.minutes = .max
        #expect(!policy.reached(details))
        #expect(!policy.reached(nil))
    }

    @Test func pendingActivityPreventsIdleCompaction() {
        var chat = FlockUpdate.Chat()
        chat.receive(.status(.done))
        chat.receive(.conversation(.queuedPrompts([.init(id: "q", text: "later")])))
        #expect(!chat.idleForCompaction)
        chat.receive(.conversation(.queuedPrompts([])))
        chat.receive(.conversation(.subagents([.init(id: "a", entryID: "e", description: "task", state: .running)])))
        #expect(!chat.idleForCompaction)
        chat.receive(.conversation(.subagents([])))
        chat.receive(.conversation(.compacting(.init(trigger: .manual, started: Date()))))
        #expect(!chat.idleForCompaction)
        chat.receive(.conversation(.compacting(nil)))
        #expect(chat.idleForCompaction)
    }

    @Test func sendNowTracksTheFirstPromptAndRespectsBlockingRequests() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.action(session: id, action: .sendNow(nil)))
        #expect(try file.load()?.session(id)?.hasSent == false)
        _ = try await engine.perform(.action(session: id, action: .sendNow(.init(text: "now"))))
        _ = try await wait(engine, id, "blocked")
        #expect(try file.load()?.session(id)?.hasSent == true)
        await #expect(throws: RuntimeError.self) {
            try await engine.perform(.action(session: id, action: .sendNow(.init(text: "later"))))
        }
        #expect(await agent.prompts == ["now"])
    }

    @Test(arguments: [nil, "first", "second"] as [String?])
    func forkPreservesSourceAndRestoresDistinctSession(target: String?) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: "parent")).selected)
        _ = try await wait(engine, id, "idle")
        let prompts = ["first", "second"].map { ConversationItem(id: $0, content: .userPrompt(UserPrompt(parts: [.typed($0)]))) }
        await agent.publish([.conversation(.upsert(prompts)), .status(.done)])
        _ = try await wait(engine, id, "done")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.fork(session: id, beforePrompt: "gone")) }
        let fork = try #require(try await engine.perform(.fork(session: id, beforePrompt: target)).selected)
        _ = try await wait(engine, fork, "idle")
        let saved = try #require(try file.load())
        #expect(saved.workspaces.first?.sessions.map(\.id) == [id, fork])
        #expect(saved.session(id)?.sessionID == "parent")
        #expect(saved.session(id)?.archived == false)
        #expect(saved.session(fork)?.sessionID == "child")
        #expect(saved.session(fork)?.directory == folder)
        #expect(saved.session(fork)?.hasSent == (target != "first"))
        #expect(await agent.forks.count == 1)
        #expect(await agent.forks.first?.sessionID == "parent")
        #expect(await agent.forks.first?.beforePrompt == target)
        let resumed = TestAgent()
        let restored = SessionEngine(file: file) { _ in resumed }
        _ = try await wait(restored, id, "idle")
        _ = try await wait(restored, fork, "idle")
        #expect(await Set(resumed.resumes.compactMap { $0 }) == ["parent", "child"])
    }

    @Test func forkRejectsBusySourceAndReusedIdentity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: "duplicate")).selected)
        _ = try await wait(engine, id, "idle")
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.fork(session: id, beforePrompt: nil)) }
        #expect(await agent.forks.isEmpty)
        await agent.publish([.status(.done)])
        _ = try await wait(engine, id, "done")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.fork(session: id, beforePrompt: nil)) }
        #expect(try file.load()?.workspaces.first?.sessions.map(\.id) == [id])
    }

    @Test func archivedSearchReadsMessagesWithoutStartingAnotherSession() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let item = ConversationItem(id: "reply", content: .assistantText("Search across messages"))
        await agent.publish([.conversation(.upsert([item])), .status(.done)])
        _ = try await wait(engine, id, "done")
        let service = FlockService(engine: engine)
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(service) {}
        }
        let client = FlockClient(endpoint: listener.endpoint)
        let live = try await client.searchMessages("across", workspace: space, limit: 2)
        #expect(live.first?.archived == false)
        _ = try await client.perform(.archive(id))
        let archived = try await client.searchMessages("across", workspace: space, limit: 2)
        #expect(archived.first?.archived == true)
        #expect(archived.first?.itemID == item.id)
        #expect(try await client.archivedMessages(id) == [item])
        #expect(await agent.resumes.count == 1)
    }

    @Test func freshConversationPreservesTheArchivedSession() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.editSession(id: id, name: "Review", notes: "Old notes"))
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.fresh(id)) }
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "No"))
        _ = try await wait(engine, id, "done")
        let fresh = try #require(try await engine.perform(.fresh(id)).selected)
        #expect(fresh != id)
        _ = try await wait(engine, fresh, "idle")
        let saved = try #require(try file.load())
        #expect(saved.session(id)?.archived == true)
        #expect(saved.session(id)?.notes == "Old notes")
        #expect(saved.session(id)?.sessionID == "agent-session")
        #expect(saved.session(fresh)?.notes == nil)
        #expect(saved.session(fresh)?.hasSent == false)
        #expect(saved.session(fresh)?.name == Provider.codex.name)
        #expect(saved.workspaces.first?.sessions.first?.id == fresh)
    }

    @Test func limitsTitlesToOneShortLine() {
        #expect(SessionTitleGenerator.shortTitle("  **Fix\nsidebar lag.** ") == "Fix sidebar lag")
        #expect(SessionTitleGenerator.shortTitle("   ") == nil)
        #expect(SessionTitleGenerator.shortTitle("Investigate missing session titles in the Mac app") ==
                "Investigate missing session titles…")
        #expect(SessionTitleGenerator.shortTitle(String(repeating: "👩🏽‍💻", count: 80))?.count == 36)
    }

    @Test func namesExistingSessionFromOldestPromptAfterHistoryLoads() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file, generateTitle: { text in
            #expect(text == "Why is the sidebar so slow?")
            return "Fix sidebar lag"
        }) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Session 1", provider: .codex,
                                                               directory: folder, resume: "existing")).selected)
        _ = try await wait(engine, id, "idle")
        let first = ConversationItem(id: "1", content: .userPrompt(.init(parts: [.typed("Why is the sidebar so slow?")])))
        let last = ConversationItem(id: "2", content: .userPrompt(.init(parts: [.typed("Thanks")])))
        await agent.publish([.conversation(.reset([last], isComplete: false)),
                             .conversation(.reset([first, last], isComplete: true)), .status(.done)])
        _ = try await wait(engine, id, "done")
        let deadline = ContinuousClock.now + .seconds(3)
        while try file.load()?.session(id)?.name != "Fix sidebar lag", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await wait(engine, id, "done").details?.sessionName == "Fix sidebar lag")
        #expect(try file.load()?.session(id)?.name == "Fix sidebar lag")
        #expect(await agent.prompts.isEmpty)
        await agent.publish([.conversation(.title("Provider title")), .status(.idle)])
        #expect(try await wait(engine, id, "idle").details?.sessionName == "Provider title")
    }

    @Test func manualRenameWinsDuringTitleGeneration() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (titles, result) = AsyncStream<String>.makeStream()
        let engine = SessionEngine(file: file, generateTitle: { _ in
            signal.yield(())
            for await title in titles { return title }
            return nil
        }) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Claude Code", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let first = ConversationItem(id: "1", content: .userPrompt(.init(parts: [.typed("Fix the parser")])))
        await agent.publish([.conversation(.reset([], isComplete: true)), .conversation(.upsert([first]))])
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            signal.finish()
        }
        defer { deadline.cancel() }
        var progress = started.makeAsyncIterator()
        try #require(await progress.next() != nil)
        _ = try await engine.perform(.rename(id: id, name: "Chosen name"))
        result.yield("Automatic")
        result.finish()
        await agent.publish([.status(.done)])
        #expect(try await wait(engine, id, "done").details?.sessionName == "Chosen name")
        #expect(await agent.renames == ["Chosen name"])
    }

    @Test func providerTitlesAndManualRenamesStayInSync() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Codex", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        await agent.publish([.conversation(.title(" Generated ")), .status(.working)])
        let chat = try await wait(engine, id, "working")
        #expect(chat.details?.sessionName == "Generated")
        _ = try await engine.perform(.editSession(id: id, name: nil, notes: "Notes"))
        #expect(await agent.renames.isEmpty)
        #expect(try file.load()?.session(id)?.name == "Generated")
        _ = try await engine.perform(.editSession(id: id, name: " Manual ", notes: "Notes"))
        _ = try await engine.perform(.rename(id: id, name: "Second"))
        #expect(await agent.renames == ["Manual", "Second"])
        await #expect(throws: RuntimeError.self) {
            try await engine.perform(.editSession(id: id, name: "Rejected", notes: "Changed"))
        }
        let saved = try #require(try file.load()?.session(id))
        #expect(saved.name == "Second")
        #expect(saved.notes == "Notes")
        await agent.publish([.conversation(.title("External")), .status(.done)])
        #expect(try await wait(engine, id, "done").details?.sessionName == "External")
        await agent.publish([.conversation(.title(nil)), .status(.working)])
        #expect(try await wait(engine, id, "working").details?.sessionName == "Codex")
        _ = try await engine.perform(.rename(id: id, name: "Local"))
        await agent.publish([.conversation(.title("Automatic")), .status(.idle)])
        #expect(try await wait(engine, id, "idle").details?.sessionName == "Local")
        #expect(try file.load()?.session(id)?.name == "Local")
    }

    @Test func restoresExplicitRenameBeforeFirstPrompt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Codex", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.rename(id: id, name: "Design"))
        let agent = TestAgent()
        let restored = SessionEngine(file: file) { _ in agent }
        _ = try await wait(restored, id, "idle")
        let deadline = ContinuousClock.now + .seconds(3)
        while await agent.renames.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await agent.renames == ["Design"])
        #expect(await agent.prompts.isEmpty)
    }

    @Test func richUpdatesRecoverAfterMissedChanges() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Chat", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let reply = ConversationItem(id: "reply", content: .assistantText("A"), isProvisional: true)
        var details = SessionStatus()
        details.contextTokens = 1024
        await agent.publish([.details(details), .conversation(.reset([reply], isComplete: true)), .status(.working)])
        let first = try await wait(engine, id, "working")
        #expect(first.details?.contextTokens == 1024)
        #expect(first.details?.sessionName == "Chat")
        #expect(first.details?.sessionID == "agent-session")
        let request = AgentRequest(id: "approval", session: .init(kind: .codex, value: "thread"), created: Date(),
                                   kind: .questions([Question(id: "q", question: "Continue?")]))
        await agent.publish([.conversation(.appendText(itemID: "reply", part: .assistantText, text: "B")), .cards([request])])
        let full = try await wait(engine, id, "blocked")
        let changed = try await engine.perform(.chat(session: id, revision: first.revision, history: first.historyID))
        let partial = try #require(try JSONDecoder().decode(FlockUpdate.self, from: JSONEncoder().encode(changed)).chat)
        #expect(partial.conversation == nil)
        var merged = try #require(first.conversation)
        merged.apply(try #require(partial.changes))
        #expect(merged == full.conversation)
        #expect(merged.items[0].content == .assistantText("AB"))
        let pending = try await engine.perform(.pending(.codex)).pending
        #expect(pending?.first?.session.value == id)
        #expect(pending?.first?.kind == request.kind)
        let missed = try await engine.perform(.chat(session: id, revision: UUID(), history: UUID()))
        #expect(missed.chat?.conversation == full.conversation)
        _ = try await engine.perform(.rename(id: id, name: "Renamed"))
        let renamed = try await engine.perform(.chat(session: id, revision: full.revision, history: full.historyID))
        #expect(renamed.chat?.details?.sessionName == "Renamed")
        #expect(renamed.chat?.changes?.isEmpty == true)
    }

    @Test func reconnectPreservesIDsWithoutResendingPrompts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).catalog?.workspaces.first)
        let id = try #require(try await engine.perform(.create(workspace: space.id, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        let idle = try await wait(engine, id, "idle")
        #expect(try await engine.perform(.chat(session: id, revision: idle.revision)).chat == nil)
        await #expect(throws: RuntimeError.self) { try await engine.perform(.send(session: id, text: "reject")) }
        #expect(try file.load()?.session(id)?.hasSent == false)
        _ = try await engine.perform(.send(session: id, text: "question"))
        let blocked = try await wait(engine, id, "blocked")
        #expect(blocked.requests.map(\.prompt) == ["Continue?"])
        await #expect(throws: RuntimeError.self) { try await engine.perform(.archive(id)) }
        await #expect(throws: RuntimeError.self) { try await engine.perform(.setClosed(workspace: space.id, closed: true)) }
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "No"))
        let done = try await wait(engine, id, "done")
        #expect(done.messages.map(\.text) == ["question", "Answer: No"])
        await #expect(throws: RuntimeError.self) { try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes")) }
        let other = try #require(try await engine.perform(.workspace(name: "Other", directory: directory.path)).catalog?.workspaces.first)
        _ = try await engine.perform(.move(session: id, workspace: other.id))
        _ = try await engine.perform(.editSession(id: id, name: "Review Now", notes: "## Next"))
        let saved = try #require(try file.load())
        #expect(saved.session(id)?.notes == "## Next")
        #expect(saved.session(id)?.name == "Review Now")
        #expect(saved.workspaces.first?.sessions.first?.id == id)
        #expect(saved.session(id)?.sessionID == "agent-session")
        let afterRestart = TestAgent()
        let restored = SessionEngine(file: file) { _ in afterRestart }
        try await restored.restore()
        _ = try await wait(restored, id, "idle")
        #expect(await afterRestart.resumes == ["agent-session"])
        #expect(await afterRestart.prompts.isEmpty)
        _ = try await restored.perform(.setClosed(workspace: other.id, closed: true))
        #expect(try file.load()?.openWorkspaces.contains { $0.id == other.id } == false)
        #expect(try file.load()?.session(id)?.archivedAt != nil)
        let archived = SessionEngine(file: file) { _ in TestAgent() }
        #expect(try await archived.perform(.catalog).catalog?.session(id)?.archived == true)
        await #expect(throws: RuntimeError.self) { try await archived.perform(.send(session: id, text: "unwanted")) }
        _ = try await archived.perform(.resume(id))
        _ = try await wait(archived, id, "idle")
        #expect(try file.load()?.openWorkspaces.contains { $0.id == other.id } == true)
        #expect(try file.load()?.session(id)?.notes == "## Next")
        #expect(try file.load()?.session(id)?.archivedAt == nil)
    }

    @Test func sessionMovesUseVisibleInsertionSlotsAcrossRestarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var catalog = Catalog()
        let ids = ["Flock/first", "Flock/archived", "Flock/last"]
        let sessions = ids.map {
            Catalog.Session(id: $0, name: $0, directory: "/", provider: nil, terminalID: $0,
                            status: "live", archived: $0 == ids[1])
        }
        catalog.workspaces = [.init(id: "Flock/project", name: "Project", sessions: sessions)]
        try file.save(catalog)

        let engine = SessionEngine(file: file) { _ in TestAgent() }
        _ = try await engine.perform(.reorder(id: ids[0], index: 2))
        let restarted = SessionEngine(file: file) { _ in TestAgent() }
        let restored = try await restarted.perform(.catalog)
        #expect(restored.catalog?.openWorkspaces.first?.sessions.map(\.id) == [ids[2], ids[1], ids[0]])
        _ = try await restarted.perform(.reorder(id: ids[0], index: 0))
        #expect(try file.load()?.openWorkspaces.first?.sessions.map(\.id) == ids)
    }

    @Test func sessionDroppedBetweenWorkspacesKeepsIdentityAndVisibleOrder() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var catalog = Catalog()
        let terminal = Catalog.Session(id: "Flock/shell", name: "Shell", directory: "/tmp", provider: nil,
                                       terminalID: "pty", status: "live", notes: "Keep this")
        let target = ["first", "hidden", "last"].map {
            Catalog.Session(id: "Flock/" + $0, name: $0, directory: "/", provider: nil, terminalID: $0,
                            status: "live", archived: $0 == "hidden")
        }
        catalog.workspaces = [
            .init(id: "Flock/source", name: "Source", sessions: [terminal]),
            .init(id: "Flock/target", name: "Target", sessions: target),
        ]
        try file.save(catalog)
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let moved = try await engine.perform(.move(session: terminal.id, workspace: "Flock/target"))
        #expect(moved.catalog?.openWorkspaces.last?.sessions.last?.id == terminal.id)
        _ = try await engine.perform(.reorder(id: terminal.id, index: 1))
        let restored = try #require(try file.load())
        #expect(restored.openWorkspaces.first?.sessions.isEmpty == true)
        let sessions = try #require(restored.openWorkspaces.last?.sessions)
        #expect(sessions.map(\.id) == [target[0].id, target[1].id, terminal.id, target[2].id])
        #expect(restored.session(terminal.id)?.terminalID == terminal.terminalID)
        #expect(restored.session(terminal.id)?.directory == terminal.directory)
        #expect(restored.session(terminal.id)?.notes == terminal.notes)
    }

    @Test func stagedLegacySessionNeverLaunchesOnRestore() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let folder = FileManager.default.temporaryDirectory.path
        let legacy = Catalog.Session(id: "Herdr/p1", name: "Claude", directory: folder, provider: "claude",
                                     sessionID: "saved-id", terminalID: "t1", status: "working")
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Herdr/w1", name: "Legacy", sessions: [legacy])]
        try file.save(catalog)
        let spaces = catalog.workspaces
        let engine = SessionEngine(file: file, legacyReader: { spaces }) { _ in agent }
        let space = try #require(try await engine.perform(.workspace(name: "Native", directory: folder)).catalog?.workspaces.first)
        #expect(try await engine.snapshot().workspaces.map(\.id) == [space.id])
        #expect(try file.load()?.workspaces.map(\.id) == [space.id])
        var stale = legacy
        stale.sessionID = "other"
        await #expect(throws: RuntimeError.self) { try await engine.perform(.importLegacy(session: stale, workspace: space.id)) }
        let id = try #require(try await engine.perform(.importLegacy(session: legacy, workspace: space.id)).selected)
        #expect(try file.load()?.session(id)?.archived == true)
        #expect(try file.load()?.session(id)?.sessionID == "saved-id")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.importLegacy(session: legacy, workspace: space.id)) }
        let restarted = SessionEngine(file: file) { _ in agent }
        try await restarted.restore()
        await #expect(throws: RuntimeError.self) { try await restarted.perform(.chat(session: id, revision: nil)) }
        #expect(await agent.resumes.isEmpty)
        let offline = SessionEngine(file: file, legacyReader: { nil }) { _ in agent }
        await #expect(throws: RuntimeError.self) { try await offline.perform(.resume(id)) }
        #expect(try file.load()?.session(id)?.archived == true)
        var active = try #require(try file.load())
        try active.update(id) { $0.archived = false }
        try file.save(active)
        let fallback = SessionEngine(file: file, legacyReader: { spaces }) { _ in agent }
        try await fallback.restore()
        #expect(try file.load()?.session(id)?.status == "disconnected")
        #expect(await agent.resumes.isEmpty)
    }

    @Test func launchCommandsMatchAgentKinds() {
        #expect(Provider.agent(command: "agy") == .antigravity)
        #expect(Provider.agent(command: "terminal") == nil)
        #expect(Provider.agent(command: "unknown") == nil)
        for provider in Provider.allCases where provider != .terminal {
            #expect(Provider.agent(command: provider.kind.rawValue) == provider)
        }
    }

    @Test func launchFromTerminalUsesShellDirectoryAndWorkspace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = FileManager.default.temporaryDirectory.path
        let id = "Flock/shell"
        let shell = Catalog.Session(id: id, name: "Shell", directory: "/", provider: nil,
                                    terminalID: "test", status: "live")
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Flock/space", name: "Project", sessions: [shell])]
        try file.save(catalog)
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        for provider in Provider.agents {
            let result = try await engine.perform(.launch(terminal: id, provider: provider, directory: folder))
            let selected = try #require(result.selected)
            #expect(result.catalog?.session(id)?.archived != true)
            #expect(result.catalog?.session(id)?.terminalID == shell.terminalID)
            #expect(result.catalog?.session(selected)?.directory == folder)
            #expect(result.catalog?.session(selected)?.provider == provider.rawValue)
            #expect(result.catalog?.openWorkspaces.first?.sessions.last?.id == selected)
            _ = try await wait(engine, selected, "idle")
        }
        _ = try await engine.perform(.archive(id))
        await #expect(throws: RuntimeError.self) {
            try await engine.perform(.launch(terminal: id, provider: .codex, directory: folder))
        }
    }
}
