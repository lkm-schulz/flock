import AgentKit
@testable import FlockKit
import Foundation
import os
import Synchronization
import Testing

private extension SessionEngine {
    func setTurnActivityLag(_ lag: TimeInterval) { turnActivityLag = lag }
}

private actor TestAgent: AgentRuntime {
    var forks: [SessionFork] = []
    var folders: [String] = []
    var wantsWorktree = false
    var role: String?
    func configureRole(_ name: String) async throws { role = name }
    func configureFolders(_ directories: [String], newWorktree: Bool) async throws {
        folders = directories
        wantsWorktree = newWorktree
    }

    func startFork(directory: String, fork: SessionFork, emit: @escaping @Sendable (AgentEvent) -> Void) -> ForkedSession {
        forks.append(fork)
        forkSink = emit
        let id = fork.sessionID == "duplicate" ? fork.sessionID : "child"
        emit(.identity(id))
        emit(.status(.idle))
        return ForkedSession(id: id, hasHistory: fork.beforePrompt != "first")
    }

    private var forkSink: (@Sendable (AgentEvent) -> Void)?
    func publishFork(_ events: [AgentEvent]) {
        for event in events { forkSink?(event) }
    }

    var resumes: [String?] = []
    var renames: [String] = []

    func renameSession(to name: String) async throws -> Bool {
        if name == "Rejected" { throw RuntimeError("Rename failed") }
        renames.append(name)
        return name != "Local"
    }

    var unloads = 0
    private var unloadFailure: String?
    func setUnloadFailure(_ reason: String?) { unloadFailure = reason }
    func unload() throws {
        if let unloadFailure { throw RuntimeError(unloadFailure) }
        unloads += 1
    }

    var modes: [String] = []
    var prepared: ForkSettings?
    func prepareFork(_ settings: ForkSettings) { prepared = settings }

    var compactions = 0
    private var rejectCompaction = false
    func rejectNextCompaction() { rejectCompaction = true }
    private var holdCompaction = false
    func holdCompactions() { holdCompaction = true }
    var interrupts = 0
    var prompts: [String] = []
    var rewinds: [String] = []
    private var ignoreCompaction = false
    /// Accepts compactions without a turn.
    func ignoreCompactions() { ignoreCompaction = true }
    private var failInterrupt = false
    func failInterrupts() { failInterrupt = true }
    private var pendingCompaction: CheckedContinuation<Void, any Error>?
    private var suspendCompaction = false
    /// Compactions start their turn, but the request fails at the interrupt.
    func failCompactionsOnInterrupt() { suspendCompaction = true }
    private var endCompactionOnReject = false
    /// A rejected prompt overlaps with the end of the compaction.
    func endCompactionOnRejection() { endCompactionOnReject = true }
    private var atInterrupt: [ConversationItem] = []
    func finishOnInterrupt(_ items: [ConversationItem]) { atInterrupt = items }
    var sink: (@Sendable (AgentEvent) -> Void)?

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) {
        resumes.append(resume)
        sink = emit
        emit(.identity(resume ?? "agent-session"))
        emit(.status(.idle))
    }

    private var exitOnReject = false
    func setExitOnReject() { exitOnReject = true }
    private var duringSubmit: (@Sendable () -> Void)?
    func setDuringSubmit(_ action: @escaping @Sendable () -> Void) { duringSubmit = action }

    func submit(_ prompt: PromptSubmission) async throws {
        let text = prompt.text
        duringSubmit?()
        if text == "reject" {
            if exitOnReject {
                sink?(.failure("Exited"))
                try await Task.sleep(for: .milliseconds(50))
            }
            if endCompactionOnReject {
                sink?(.status(.done))
                try await Task.sleep(for: .milliseconds(50))
            }
            throw RuntimeError("Rejected")
        }
        prompts.append(text)
        sink?(.message(role: "user", text: text))
        sink?(.request(id: "confirm", prompt: "Continue?", choices: ["Yes", "No"]))
    }

    var previewPending = false

    func perform(_ action: AgentAction) async throws -> FlockUpdate {
        if case let .fileRewindPreview(id, _) = action {
            if id == "old" {
                previewPending = true
                defer { previewPending = false }
                try await Task.sleep(for: .seconds(5))
            }
            return FlockUpdate()
        }
        if case let .rewind(id, _) = action {
            rewinds.append(id)
            return FlockUpdate()
        }
        if case let .setting(.mode, value) = action {
            if value == "rejected" { throw RuntimeError("Mode rejected") }
            modes.append(value)
            return FlockUpdate()
        }
        if case .compact = action {
            compactions += 1
            if rejectCompaction {
                rejectCompaction = false
                throw RuntimeError("Compaction rejected")
            }
            if ignoreCompaction { return FlockUpdate() }
            sink?(.status(.working))
            if suspendCompaction { try await withCheckedThrowingContinuation { pendingCompaction = $0 } }
            if !holdCompaction { sink?(.status(.done)) }
            return FlockUpdate()
        }
        if case let .shellCommand(_, directory) = action {
            guard !directory.isEmpty else { throw RuntimeError("Missing directory") }
            return FlockUpdate()
        }
        guard case let .sendNow(prompt) = action else { throw AgentError.unsupported("Session action") }
        if let prompt { try await submit(prompt) }
        return FlockUpdate()
    }

    func publish(_ events: [AgentEvent]) {
        for event in events { sink?(event) }
    }

    func interrupt() throws {
        interrupts += 1
        if failInterrupt { throw RuntimeError("Interrupt failed") }
        pendingCompaction?.resume(throwing: RuntimeError("Compaction interrupted"))
        pendingCompaction = nil
        if !atInterrupt.isEmpty { sink?(.conversation(.upsert(atInterrupt))) }
        sink?(.status(.idle))
    }

    func answer(id: String, choice: String) {
        sink?(.resolved(id))
        sink?(.message(role: "assistant", text: "Answer"))
        sink?(.delta(": " + choice))
        sink?(.status(.done))
    }

    var stops = 0
    func stop() {
        stops += 1
        sink?(.failure("Stopped"))
    }
}

private final class TestPower: SystemPower {
    private let awake = OSAllocatedUnfairLock(initialState: true)
    var isFullyAwake: Bool { awake.withLock { $0 } }
    func setFullyAwake(_ value: Bool) { awake.withLock { $0 = value } }
    func onWillSleep(_ handler: @escaping @Sendable () async -> Void) {}
    func onFullWake(_ handler: @escaping @Sendable () async -> Void) {}
}

private final class FakeTerminals: HandoffTerminals {
    struct State {
        var launch: CLIResume?
        var name: String?
        var endpoints: [String: String]?
        var missingExecutable = false
        var failLaunch = false
        var failListing = false
        var finished: [CoreTerminals.Terminal] = []
        var removed: [String] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let file: RecoveryFile<Catalog>

    init(_ file: RecoveryFile<Catalog>) { self.file = file }

    func validate(_ resume: CLIResume) throws {
        if state.withLock({ $0.missingExecutable }) { throw RuntimeError("hc: executable not found") }
    }

    func launch(_ resume: CLIResume, name: String) throws {
        let saved = try file.load()?.workspaces.flatMap(\.sessions).first { $0.sessionID == resume.sessionID }
        #expect(saved?.handoffTerminalID == name)
        try state.withLock {
            $0.launch = resume
            if $0.failLaunch { throw RuntimeError("launch failed") }
            $0.name = name
        }
    }

    func removeFinished(_ address: String, in endpoints: [String: String]) {
        state.withLock { $0.removed.append(address) }
    }

    func list(in endpoints: [String: String], includingFinished: Bool) throws -> CoreTerminals {
        try state.withLock {
            $0.endpoints = endpoints
            if $0.failListing { throw RuntimeError("listing failed") }
            var entries = includingFinished ? $0.finished : []
            if let name = $0.name { entries.append(.init(address: "t1", name: name, cwd: "/", state: "live")) }
            return CoreTerminals(terminals: entries)
        }
    }
}

struct SessionEngineTests {
    private let power = TestPower()
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: RecoveryFile<Catalog> { RecoveryFile(catalogAt: directory.appending(path: "state.json")) }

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

    @Test func anotherInstallationOwnsAnOpenAgentSession() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = directory.appending(path: "Other")
        let first = SessionEngine(file: RecoveryFile(catalogAt: peer.appending(path: "state.json"))) { _ in TestAgent() }
        let second = SessionEngine(file: file, peerDirectories: { [peer] }) { _ in TestAgent() }
        let folder = FileManager.default.temporaryDirectory.path
        let workspace = FlockCommand.workspace(name: "Project", directory: folder)
        let source = try #require(try await first.perform(workspace).selected)
        let target = try #require(try await second.perform(workspace).selected)
        _ = try await first.perform(.create(workspace: source, name: "One", provider: .codex, directory: folder, resume: "thread"))
        await #expect(throws: RuntimeError.self) {
            _ = try await second.perform(.create(workspace: target, name: "Two", provider: .codex, directory: folder, resume: "thread"))
        }
        _ = try await second.perform(.create(workspace: target, name: "Three", provider: .codex, directory: folder, resume: "other"))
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

    @Test func launchChecksExtraFoldersAndSavesClaudeWorktree() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "Project")
        let extra = directory.appending(path: "Other project")
        let checkout = directory.appending(path: "Checkout")
        for url in [project, extra, checkout] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        try trust.grant(ClaudeFolder(project.path))
        let agent = TestAgent()
        let engine = SessionEngine(file: file, claudeTrust: trust) { _ in agent }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: project.path)).selected)
        let id = try #require(try await engine.perform(.create(
            workspace: space, name: "Review", provider: .claude, directory: project.path, resume: nil,
            additionalDirectories: [extra.path, project.path, extra.path], newWorktree: true, agentRole: "reviewer"
        )).selected)
        let pending = try #require(await engine.state.session(id)?.pendingClaudeTrust)
        let expected = try ClaudeFolder(extra.path)
        #expect(pending == expected)
        #expect(await agent.resumes.isEmpty)
        _ = try await engine.perform(.trustClaudeFolder(session: id, folder: pending))
        _ = try await wait(engine, id, "idle")
        let root = try ClaudeFolder(project.path).path
        #expect(await agent.folders == [pending.path, root])
        #expect(await agent.wantsWorktree)
        #expect(await agent.role == "reviewer")
        await agent.publish([.worktreeDirectory(checkout.path), .status(.done)])
        _ = try await wait(engine, id, "done")
        let saved = try #require(try file.load()?.session(id))
        #expect(saved.directory == checkout.path)
        #expect(saved.additionalDirectories == [pending.path, root])
        #expect(saved.pendingWorktree == nil)
        await engine.stopAgents()
        try trust.grant(ClaudeFolder(checkout.path))
        try FileManager.default.removeItem(at: extra)
        let next = TestAgent()
        let restored = SessionEngine(file: file, claudeTrust: trust) { _ in next }
        try await restored.restore()
        #expect(await restored.state.session(id)?.missingFolder == pending.path)
        #expect(await next.resumes.isEmpty)
        await #expect(throws: RuntimeError.self) {
            try await restored.perform(.removeMissingFolder(session: id, path: root))
        }
        _ = try await restored.perform(.removeMissingFolder(session: id, path: pending.path))
        _ = try await wait(restored, id, "idle")
        #expect(await next.folders == [root])
        #expect(await !next.wantsWorktree)
        #expect(await next.role == "reviewer")
        #expect(await restored.state.session(id)?.missingFolder == nil)
        await next.publish([.failure("Agent unavailable")])
        _ = try await wait(restored, id, "disconnected")
        await #expect(throws: RuntimeError.self) {
            try await restored.perform(.reconnectWithDefaultRole(session: id, role: "other"))
        }
        _ = try await restored.perform(.reconnectWithDefaultRole(session: id, role: "reviewer"))
        _ = try await wait(restored, id, "idle")
        #expect(await restored.state.session(id)?.agentRole == nil)
        #expect(await restored.state.session(id)?.additionalDirectories == [root])
        await restored.stopAgents()
    }

    @Test func claudeTrustCoversCreationResumeRestoreAndFork() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let agent = TestAgent()
        let engine = SessionEngine(file: file, claudeTrust: trust) { _ in agent }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: project.path)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: project.path, resume: "saved")).selected)
        let folder = try #require(await engine.state.session(id)?.pendingClaudeTrust)
        #expect(await engine.state.session(id)?.status == "disconnected")
        _ = try await engine.perform(.resume(id))
        #expect(await agent.resumes.isEmpty)
        let restored = SessionEngine(file: file, claudeTrust: trust) { _ in agent }
        try await restored.restore()
        #expect(await restored.state.session(id)?.pendingClaudeTrust == folder)
        #expect(await agent.resumes.isEmpty)
        _ = try await restored.perform(.trustClaudeFolder(session: id, folder: folder))
        _ = try await wait(restored, id, "idle")
        #expect(await agent.resumes == ["saved"])
        #expect(await restored.state.session(id)?.pendingClaudeTrust == nil)
        await restored.stopAgents()
        let trusted = SessionEngine(file: file, claudeTrust: trust) { _ in agent }
        try await trusted.restore()
        _ = try await wait(trusted, id, "idle")
        #expect(await agent.resumes == ["saved", "saved"])
        try FileManager.default.removeItem(at: trust.url)
        await #expect(throws: ClaudeTrust.Required.self) { try await trusted.perform(.fork(session: id, beforePrompt: nil)) }
        #expect(await agent.forks.isEmpty)
    }

    @Test func claudeTrustStartsOnlyWaitingOpenSessionsInTheSameFolder() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appending(path: "Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let engine = SessionEngine(file: file, claudeTrust: trust) { _ in TestAgent() }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: directory.path)).selected)
        func create(in path: String) async throws -> String {
            try #require(try await engine.perform(.create(workspace: space, name: "Claude", provider: .claude,
                                                         directory: path, resume: nil)).selected)
        }
        let first = try await create(in: directory.path)
        let second = try await create(in: directory.path)
        let archived = try await create(in: directory.path)
        let separate = try await create(in: other.path)
        _ = try await engine.perform(.archive(archived))
        _ = try await engine.perform(.trustClaudeFolder(session: first, folder: ClaudeFolder(directory.path)))
        _ = try await wait(engine, first, "idle")
        _ = try await wait(engine, second, "idle")
        #expect(await engine.state.session(archived)?.archived == true)
        #expect(await engine.sessions[archived]?.connection == nil)
        #expect(await engine.state.session(separate)?.pendingClaudeTrust != nil)
    }

    @Test func claudeTrustRejectsStaleConsentAndReplacementDirectories() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "Project")
        let nested = project.appending(path: "Subproject")
        let alias = directory.appending(path: "Alias")
        let manager = FileManager.default
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: project)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let engine = SessionEngine(file: file, claudeTrust: trust) { _ in TestAgent() }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: project.path)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "New", provider: .claude,
                                                               directory: alias.path, resume: nil)).selected)
        let folder = try #require(await engine.state.session(id)?.pendingClaudeTrust)
        #expect(try folder == ClaudeFolder(project.path))
        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: nested)
        await #expect(throws: RuntimeError.self) { try await engine.perform(.trustClaudeFolder(session: id, folder: folder)) }
        #expect(try !trust.contains(folder))
        try trust.grant(folder)
        #expect(try !trust.contains(ClaudeFolder(nested.path)))
        try manager.moveItem(at: project, to: directory.appending(path: "Old"))
        try manager.createDirectory(at: project, withIntermediateDirectories: true)
        #expect(try !trust.contains(ClaudeFolder(project.path)))
        try Data("invalid".utf8).write(to: trust.url)
        #expect(throws: RuntimeError.self) { try trust.contains(folder) }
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

    @Test func effortChangesAreRecordedAndSurviveARestart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        func effort(_ value: String) -> AgentEvent {
            .details(SessionStatus(settings: [AgentSetting(
                id: .effort, label: "Effort", options: [.init(id: "low", label: "Low"), .init(id: "high", label: "High")],
                current: value
            )]))
        }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        // The first value and changes before the first prompt add no line.
        await agent.publish([effort("high"), effort("low"), .status(.working)])
        #expect(try await wait(engine, id, "working").details?.settingChanges == nil)
        let prompt = ConversationItem(id: "u", timestamp: Date(), content: .userPrompt(UserPrompt(text: "Go")))
        await agent.publish([.conversation(.reset([prompt], isComplete: true)), effort("low"), effort("high"), .status(.done)])
        let changed = try #require(try await wait(engine, id, "done").details?.settingChanges)
        #expect(changed.map(\.text) == ["Effort changed from Low to High"])
        #expect(changed.map(\.afterItemID) == ["u"])
        #expect(changed.map(\.promptCount) == [1] && changed.map(\.duringTurn) == [true])

        let next = TestAgent()
        let restarted = SessionEngine(file: file) { _ in next }
        _ = try await wait(restarted, id, "idle")
        await next.publish([.conversation(.reset([prompt], isComplete: true)), effort("high"), .status(.working)])
        #expect(try await wait(restarted, id, "working").details?.settingChanges == changed)
        // The provider came back with the earlier effort, so the recorded change no longer applies.
        await next.publish([effort("low"), .status(.done)])
        #expect(try await wait(restarted, id, "done").details?.settingChanges == [])
    }

    @Test func promptCacheLifetimeReadsStoredMinutes() throws {
        let domain = "flock.test." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: domain))
        defer { store.removePersistentDomain(forName: domain) }
        store.set(28, forKey: "codexMaxIdleMinutes")
        store.set(-1, forKey: "claudeMaxIdleMinutes")
        let lifetime = PromptCacheLifetime.current(in: store)
        #expect(lifetime.minutes(for: .codex) == 28)
        #expect(lifetime.minutes(for: .claude) == 55)
        store.set(60, forKey: "claudeMaxIdleMinutes")
        #expect(PromptCacheLifetime.current(in: store).minutes(for: .claude) == 60)
    }

    @Test func approvalShowsIdleTimeUntilWorkResumes() throws {
        let session = Catalog.Session(id: "id", name: "Chat", directory: nil, provider: "codex", terminalID: "", status: "working")
        var runtime = RuntimeSession()
        let output = Date(timeIntervalSinceNow: -720)
        var request = AgentRequest(id: "approval", session: .init(kind: .codex, value: "id"), created: Date(),
                                   kind: .approval(Approval(subject: .fileChange([]), options: [])))
        runtime.apply(.cards([request]), previousStatus: "working")
        func snapshot() throws -> FlockUpdate.Chat {
            try #require(runtime.update(for: session, revision: nil, history: nil).chat)
        }
        #expect(try snapshot().details?.idleSince == request.created)
        let item = ConversationItem(id: "reply", timestamp: output, content: .assistantText("A"))
        runtime.apply(.conversation(.upsert([item])), previousStatus: "blocked")
        let blocked = try snapshot()
        #expect(blocked.status == "blocked")
        #expect(blocked.cards == [request])
        let since = try #require(blocked.details?.idleSince)
        #expect(abs(since.timeIntervalSince(output)) < 1)
        request.blocksTurn = false
        runtime.apply(.cards([request]), previousStatus: "blocked")
        #expect(try snapshot().status == "working")
        #expect(try snapshot().details?.idleSince == nil)
    }

    @Test func idleCompactionCountsToolInvocationOnlyOnce() throws {
        var session = RuntimeSession()
        var tool = ToolUse(id: "tool", name: "Bash", kind: .other)
        var item = ConversationItem(id: "tool", content: .tool(tool))
        session.apply(.conversation(.upsert([item])), previousStatus: "working")
        let start = try #require(session.lastAgentOutput)
        tool.output = "progress"
        item.content = .tool(tool)
        session.apply(.conversation(.upsert([item])), previousStatus: "working")
        tool.status = .completed
        item.content = .tool(tool)
        session.apply(.conversation(.upsert([item])), previousStatus: "working")
        #expect(session.lastAgentOutput == start)
    }

    @Test func idleCompactionIgnoresRestoredHistoryAndStatusChanges() throws {
        var session = RuntimeSession()
        let reply = ConversationItem(id: "reply", timestamp: Date().addingTimeInterval(-3600),
                                     content: .assistantText("Answer"))
        session.apply(.conversation(.upsert([reply])), previousStatus: "working")
        let output = try #require(session.lastAgentOutput)
        #expect(ContinuousClock.now - output > .seconds(55 * 60))
        session.apply(.status(.connecting), previousStatus: "working")
        session.apply(.conversation(.reset([reply], isComplete: true)), previousStatus: "connecting")
        session.apply(.idleWithHistory, previousStatus: "connecting")
        #expect(session.lastAgentOutput == output)
        session.apply(.conversation(.appendText(itemID: reply.id, part: .assistantText, text: "!")), previousStatus: "done")
        #expect(try #require(session.lastAgentOutput) > output)
    }

    @Test func idleCompactionExpiresUntilNextPrompt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        var details = SessionStatus()
        details.contextTokens = IdleCompaction().tokens
        await agent.publish([.details(details)])
        func turn() async throws {
            _ = try await engine.perform(.send(session: id, text: "review"))
            _ = try await wait(engine, id, "blocked")
            _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
            _ = try await wait(engine, id, "done")
        }
        try await turn()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(3 * 3600))
        #expect(await agent.compactions == 0)
        await agent.publish([.status(.working), .details(details), .status(.idle)])
        _ = try await wait(engine, id, "idle")
        let domain = "flock.test." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: domain))
        defer { store.removePersistentDomain(forName: domain) }
        store.set(240, forKey: "codexMaxIdleMinutes")
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: .current(in: store), power: power, now: .now + .seconds(3 * 3600))
        #expect(await agent.compactions == 0)
        try await turn()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        #expect(await agent.compactions == 1)
    }

    /// A Codex session after a finished turn, with a context large enough for `IdleCompaction()`.
    private func finishedSession(_ agent: TestAgent, _ engine: SessionEngine) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        var details = SessionStatus()
        details.contextTokens = IdleCompaction().tokens
        await agent.publish([.details(details)])
        _ = try await engine.perform(.send(session: id, text: "review"))
        _ = try await wait(engine, id, "blocked")
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        return id
    }

    @Test func idleCompactionWaitsForFullWake() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        _ = try await finishedSession(agent, engine)
        power.setFullyAwake(false)
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        #expect(await agent.compactions == 0)
        power.setFullyAwake(true)
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(52 * 60))
        #expect(await agent.compactions == 1)
    }

    @Test(arguments: [true, false])
    func sleepCancelsIdleCompactionWithoutTrace(seen: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await finishedSession(agent, engine)
        if seen { _ = try await engine.perform(.seen(id)) }
        let resting = seen ? "idle" : "done"
        await agent.holdCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        await agent.publish([.conversation(.compacting(.init(trigger: nil, started: Date())))])
        _ = try await wait(engine, id, "working")
        #expect(try await engine.snapshot().restingStatuses == [id: resting])
        #expect(try await engine.snapshot().session(id)?.turn == nil)

        let end = ConversationItem(id: "end", timestamp: Date(), content: .turnEnded(.init(outcome: .interrupted)))
        await agent.finishOnInterrupt([end])
        await engine.cancelIdleCompactions()
        // Codex can report the end of the turn after the idle status.
        // A read session is idle already, so only an item tells that the engine processed the events.
        func marker(_ id: String) -> AgentEvent {
            upsert(ConversationItem(id: id, timestamp: Date(), content: .notice(.init(kind: .info, text: "Marker"))))
        }
        await agent.publish([.conversation(.compacting(nil)), .conversation(.upsert([end])), .idleWithHistory, marker("first")])
        try await waitForItem(engine, id, "first")
        let chat = try await wait(engine, id, resting)
        #expect(chat.conversation?.items.contains { $0.id == "end" } != true)
        let catalog = try await engine.snapshot()
        #expect(catalog.restingStatuses == nil)
        #expect(catalog.session(id)?.turn == nil)
        await agent.publish([.conversation(.reset([end], isComplete: true)), .idleWithHistory, marker("second")])
        try await waitForItem(engine, id, "second")
        #expect(try await wait(engine, id, resting).conversation?.items.contains { $0.id == "end" } != true)

        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(56 * 60))
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        #expect(await agent.compactions == 1)
    }

    @Test func cancelledIdleCompactionRepeatsBeforeCutoff() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await finishedSession(agent, engine)
        await agent.holdCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        _ = try await wait(engine, id, "working")
        await engine.cancelIdleCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(52 * 60))
        #expect(await agent.compactions == 2)
    }

    @Test func sleepKeepsTurnsAndManualCompactions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await finishedSession(agent, engine)
        await agent.holdCompactions()
        _ = try await engine.perform(.action(session: id, action: .compact))
        _ = try await wait(engine, id, "working")
        await engine.cancelIdleCompactions()
        #expect(await agent.interrupts == 0)
        #expect(try await engine.snapshot().restingStatuses == nil)
        await agent.publish([.status(.done)])
        _ = try await wait(engine, id, "done")

        _ = try await engine.perform(.send(session: id, text: "next"))
        _ = try await wait(engine, id, "blocked")
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        _ = try await wait(engine, id, "working")
        // A prompt sent during an idle compaction makes the turn one of the user.
        _ = try await engine.perform(.send(session: id, text: "meanwhile"))
        _ = try await wait(engine, id, "blocked")
        await engine.cancelIdleCompactions()
        #expect(await agent.interrupts == 0)
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        #expect(try await engine.snapshot().restingStatuses == nil)
    }

    private func upsert(_ items: ConversationItem...) -> AgentEvent { .conversation(.upsert(items)) }

    private func ending(_ id: String, _ outcome: TurnEnd.Outcome) -> ConversationItem {
        ConversationItem(id: id, timestamp: Date(), content: .turnEnded(.init(outcome: outcome)))
    }

    /// A session with one read turn and an idle compaction that runs.
    private func compactingSession(_ agent: TestAgent, _ engine: SessionEngine) async throws -> String {
        let id = try await finishedSession(agent, engine)
        let prompt = ConversationItem(id: "u", timestamp: Date(), content: .userPrompt(UserPrompt(text: "review")))
        await agent.publish([upsert(prompt, ending("first", .completed)), .status(.done)])
        _ = try await waitForItem(engine, id, "first")
        _ = try await engine.perform(.seen(id))
        await agent.holdCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        await agent.publish([.conversation(.compacting(.init(trigger: nil, started: Date())))])
        _ = try await wait(engine, id, "working")
        return id
    }

    @discardableResult
    private func waitForItem(_ engine: SessionEngine, _ id: String, _ item: String) async throws -> [String] {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let items = try await engine.perform(.chat(session: id, revision: nil)).chat?.conversation?.items ?? []
            if items.contains(where: { $0.id == item }) { return items.map(\.id) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw RuntimeError("No item \(item)")
    }

    @Test func cancelledIdleCompactionHidesOnlyItsEnd() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        func notice(_ id: String, _ text: String, _ kind: Notice.Kind = .apiError) -> ConversationItem {
            ConversationItem(id: id, timestamp: Date(), content: .notice(.init(kind: kind, text: text)))
        }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        await agent.finishOnInterrupt([
            notice("problem:history", "Rate limit exceeded"), notice("warning:1", "Low disk", .warning), ending("end", .interrupted),
        ])
        await engine.cancelIdleCompactions()
        #expect(try await waitForItem(engine, id, "warning:1") == ["u", "first", "problem:history", "warning:1"])
        // Codex reuses these IDs.
        await agent.publish([upsert(notice("problem:history", "Not found")), upsert(notice("marker", "Marker"))])
        #expect(try await waitForItem(engine, id, "marker") == ["u", "first", "problem:history", "warning:1", "marker"])

        let next = TestAgent()
        let restarted = SessionEngine(file: file) { _ in next }
        _ = try await wait(restarted, id, "idle")
        await next.publish([.conversation(.reset([
            ending("end", .interrupted), notice("warning:1", "Again", .warning),
        ], isComplete: true))])
        #expect(try await waitForItem(restarted, id, "warning:1") == ["warning:1"])
    }

    @Test func reloadedHistoryHidesOnlyTheEndOfTheCancelledCompaction() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        await engine.cancelIdleCompactions()
        _ = try await wait(engine, id, "idle")
        func prompt(_ id: String) -> ConversationItem {
            ConversationItem(id: id, timestamp: Date(), content: .userPrompt(UserPrompt(text: id)))
        }
        await agent.publish([.conversation(.reset([
            prompt("older"), ending("stopped", .interrupted), prompt("u"), ending("first", .completed),
            ending("end", .interrupted), prompt("later"), ending("stopped later", .interrupted),
        ], isComplete: true))])
        #expect(try await waitForItem(engine, id, "stopped later")
                == ["older", "stopped", "u", "first", "later", "stopped later"])
    }

    @Test func rejectedPromptKeepsIdleCompaction() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        await #expect(throws: (any Error).self) { try await engine.perform(.send(session: id, text: "reject")) }
        var catalog = try await engine.snapshot()
        #expect(catalog.session(id)?.turn == nil)
        #expect(catalog.restingStatuses == [id: "idle"])
        await agent.endCompactionOnRejection()
        await #expect(throws: (any Error).self) { try await engine.perform(.send(session: id, text: "reject")) }
        _ = try await wait(engine, id, "idle")
        catalog = try await engine.snapshot()
        #expect(catalog.session(id)?.turn == nil)
        #expect(catalog.restingStatuses == nil)
    }

    @Test func failingInterruptsEndTheCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        _ = try await compactingSession(agent, engine)
        await agent.failInterrupts()
        let cancellation = Task { await engine.cancelIdleCompactions() }
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            cancellation.cancel()
        }
        await cancellation.value
        limit.cancel()
        #expect(await agent.interrupts == 10)
    }

    @Test func sleepLimitEndsTheCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        _ = try await finishedSession(agent, engine)
        await agent.ignoreCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        let start = ContinuousClock.now
        let cancellation = Task { await engine.cancelIdleCompactions() }
        try await Task.sleep(for: .milliseconds(300))
        cancellation.cancel()
        await cancellation.value
        #expect(ContinuousClock.now - start < .seconds(2))
        // An accepted compaction without a turn doesn't delay the next sleep either.
        while try await engine.snapshot().restingStatuses != nil {
            try #require(ContinuousClock.now - start < .seconds(10), "Idle compaction without a turn still tracked")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func disconnectedAgentEndsIdleCompaction() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        await agent.publish([.failure("Connection lost")])
        _ = try await wait(engine, id, "disconnected")
        await engine.cancelIdleCompactions()
        #expect(await agent.interrupts == 0)
        #expect(try await engine.snapshot().restingStatuses == nil)
        // The daemon of Codex continues the turn while Flock is disconnected.
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        #expect(try await engine.snapshot().restingStatuses == [id: "idle"])
        #expect(try await engine.snapshot().session(id)?.turn == nil)
        await agent.publish([.status(.done)])
        _ = try await wait(engine, id, "idle")
    }

    @Test func forkKeepsMarksOfIdleCompactions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let fork = TestAgent()
        let agents = OSAllocatedUnfairLock(initialState: [agent, fork])
        let engine = SessionEngine(file: file) { _ in agents.withLock { $0.removeFirst() } }
        let id = try await compactingSession(agent, engine)
        await agent.finishOnInterrupt([ending("end", .interrupted)])
        await engine.cancelIdleCompactions()
        _ = try await wait(engine, id, "idle")
        let copy = try #require(try await engine.perform(.fork(session: id, beforePrompt: nil)).selected)
        await fork.publishFork([.conversation(.reset([
            ending("first", .completed), ending("end", .interrupted), ending("last", .completed),
        ], isComplete: true))])
        #expect(try await waitForItem(engine, copy, "last") == ["first", "last"])
    }

    @Test func failedRequestAfterCancellationShowsNoError() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await finishedSession(agent, engine)
        await agent.failCompactionsOnInterrupt()
        let request = Task {
            await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        }
        _ = try await wait(engine, id, "working")
        await engine.cancelIdleCompactions()
        await request.value
        let chat = try await wait(engine, id, "idle")
        #expect(chat.conversation?.items.contains { if case .notice = $0.content { true } else { false } } != true)
    }

    @Test func completedIdleCompactionIsNoNewTurn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        func report() async throws -> SessionActivityReport {
            try #require(try await engine.perform(.activity(session: id, scope: .catchUp, generate: false, page: 0)).activity)
        }
        let turns = try await report().turns
        let boundary = ConversationItem(id: "boundary", timestamp: Date(), content: .compaction(summary: nil))
        await agent.publish([.conversation(.compacting(nil)), upsert(boundary), upsert(ending("end", .completed)), .status(.done)])
        try await waitForItem(engine, id, "end")
        _ = try await wait(engine, id, "idle")
        #expect(try await report().turns == turns)
        // The same history after a reload.
        let items = try #require(try await engine.perform(.chat(session: id, revision: nil)).chat?.conversation?.items)
        await agent.publish([.conversation(.reset(items, isComplete: true)), .status(.working), upsert(ending("next", .completed))])
        try await waitForItem(engine, id, "next")
        #expect(try await report().turns == turns + 1)
        // Completed before sleep, so not worth another request before the cutoff.
        await engine.cancelIdleCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(52 * 60))
        #expect(await agent.compactions == 1)
    }

    @Test func cancelledIdleCompactionIsNoNewTurn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await compactingSession(agent, engine)
        // Claude Code answers the interrupt with a reply and a completed turn.
        let reply = ConversationItem(id: "reply", timestamp: Date(), content: .assistantText("Compaction canceled."))
        await agent.finishOnInterrupt([reply, ending("end", .completed)])
        await engine.cancelIdleCompactions()
        // The final reply of the next turn replaces the live one, which rebuilds the timeline.
        await agent.publish([.status(.working), .conversation(.remove(["live"])), upsert(ending("next", .completed))])
        try await waitForItem(engine, id, "next")
        let report = try await engine.perform(.activity(session: id, scope: .catchUp, generate: false, page: 0)).activity
        #expect(report?.turns == 2)
    }

    @Test func completedIdleCompactionKeepsSeenSessionSeen() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let id = try await finishedSession(agent, engine)
        _ = try await engine.perform(.seen(id))
        await agent.holdCompactions()
        await engine.compactIdleSessions(using: IdleCompaction(), lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(51 * 60))
        _ = try await wait(engine, id, "working")
        let end = ConversationItem(id: "end", timestamp: Date(), content: .turnEnded(.init(outcome: .completed)))
        await agent.publish([.idleWithHistory, .conversation(.upsert([end])), .status(.done)])
        try await waitForItem(engine, id, "end")
        let chat = try await wait(engine, id, "idle")
        #expect(chat.conversation?.items.last == end)
        await agent.publish([.status(.working), .status(.done)])
        _ = try await wait(engine, id, "done")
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
        policy.absolute = false
        policy.percent = 60
        var details = SessionStatus()
        details.contextWindowSize = 150_000
        details.contextTokens = 90_000
        _ = try await engine.perform(.send(session: id, text: "first"))
        _ = try await wait(engine, id, "blocked")
        await agent.publish([.details(details)])
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(300))
        #expect(await agent.compactions == 0)
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(90))
        #expect(await agent.compactions == 0)
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(120))
        #expect(await agent.compactions == 1)
        await agent.publish([.status(.idle)])
        _ = try await wait(engine, id, "idle")
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(600))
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
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(120))
        #expect(await agent.compactions == 1)
        _ = try await engine.perform(.seen(id))
        _ = try await engine.perform(.unseen(id))
        policy.tokens = 90_000
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(120))
        #expect(await agent.compactions == 2)
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        await agent.publish([.conversation(.compacting(nil)), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.snapshot().session(id)?.manuallyUnread == true)
    }

    @Test func pendingFilePreviewAllowsNewSelectionAndConversationRewind() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let old = Task {
            try await engine.perform(.action(session: id, action: .fileRewindPreview("old", lastSeenPromptID: "last")))
        }
        defer { old.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while await !agent.previewPending && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await agent.previewPending)
        _ = try await engine.perform(.action(session: id, action: .fileRewindPreview("last", lastSeenPromptID: "last")))
        _ = try await engine.perform(.action(session: id, action: .rewind("last")))
        #expect(await agent.rewinds == ["last"])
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
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(600))
        #expect(await agent.compactions == 1)
        try await turn()
        _ = try await engine.perform(.action(session: id, action: .rewind("prompt")))
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(600))
        #expect(await agent.compactions == 1)
        try await turn()
        await agent.rejectNextCompaction()
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(600))
        await engine.compactIdleSessions(using: policy, lifetime: PromptCacheLifetime(), power: power, now: .now + .seconds(900))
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

    @Test func idleCompactionRespectsExplicitOptOuts() throws {
        let domain = "flock.test." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: domain))
        defer { store.removePersistentDomain(forName: domain) }
        let initial = IdleCompaction.current(in: store)
        #expect(initial.enabled && initial.absolute)
        store.set(false, forKey: IdleCompaction.Key.enabled)
        store.set(false, forKey: IdleCompaction.Key.absolute)
        let saved = IdleCompaction.current(in: store)
        #expect(!saved.enabled && !saved.absolute)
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
        policy.enabled = false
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

    @Test func firstShellCommandMakesTheSessionResumable() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        #expect(try file.load()?.session(id)?.hasSent == false)
        await #expect(throws: RuntimeError.self) {
            try await engine.perform(.action(session: id, action: .shellCommand("pwd", directory: "")))
        }
        #expect(try file.load()?.session(id)?.hasSent == false)
        _ = try await engine.perform(.action(session: id, action: .shellCommand("pwd", directory: folder)))
        #expect(try file.load()?.session(id)?.hasSent == true)
        #expect(await agent.prompts.isEmpty)
    }

    @Test(arguments: [true, false])
    func attachmentOwnershipFollowsTurnsAndForks(empty: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let name = UUID().uuidString + ".png"
        let image = FlockPaths.attachments.appending(path: "nested/../" + name)
        let external = directory.appending(path: UUID().uuidString + ".png")
        let other = FlockPaths.attachments.appending(path: "other.png")
        let prompt = PromptSubmission(text: "review", files: [image, image, external, other])
        _ = try await engine.perform(.submit(session: id, prompt: prompt))
        _ = try await wait(engine, id, "blocked")
        let blocked = try #require(try file.load()?.session(id))
        #expect(blocked.attachmentIDs == [name])
        #expect(blocked.protectsAttachments)
        let finish = Date()
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")
        let finished = try #require(try file.load()?.session(id))
        #expect(!finished.protectsAttachments)
        let finishedAt = try #require(finished.attachmentActivity)
        #expect(finishedAt >= finish)

        let previousService = RecoveryFile<Catalog>(url: directory.appending(path: "state.json"), version: 2)
        #expect(throws: Error.self) { try previousService.load() }
        let first = ConversationItem(id: "first", content: .userPrompt(UserPrompt(parts: [.typed("review")])))
        await agent.publish([.conversation(.upsert([first]))])
        _ = try await waitForItem(engine, id, "first")
        let fork = try #require(try await engine.perform(.fork(session: id, beforePrompt: empty ? "first" : nil)).selected)
        _ = try await wait(engine, fork, "idle")
        let expected: Set<String>? = empty ? nil : [name]
        #expect(try file.load()?.session(fork)?.attachmentIDs == expected)
        let previous = RecoveryFile<Catalog>(catalogAt: directory.appending(path: "state.previous.json"))
        #expect(try previous.load()?.session(fork)?.attachmentIDs == expected)
        let next = Date()
        _ = try await engine.perform(.send(session: id, text: "more"))
        let updated = try #require(try file.load()?.session(id))
        #expect(updated.attachmentIDs == [name])
        let submittedAt = try #require(updated.attachmentActivity)
        #expect(submittedAt >= next)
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
        let model = AgentSetting(id: .model, label: "Model", current: "model-id", currentLabel: "Model A")
        await agent.publish([.details(SessionStatus(settings: [model])), .conversation(.upsert([item])), .status(.done)])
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
        #expect(try await client.sessionFacts().facts[id]?.messages == 1)
        _ = try await client.perform(.archive(id))
        let saved = try #require(try file.load()?.session(id))
        #expect(saved.startedAt != nil)
        #expect(saved.modelName == "Model A")
        let facts = try #require(try await client.sessionFacts().facts[id])
        #expect(facts.messages == 1)
        #expect(facts.lastActive == nil)
        #expect(facts.model == "Model A")
        #expect(try await client.lastExchange(id) != nil)
        let archived = try await client.searchMessages("across", workspace: space, limit: 2)
        #expect(archived.first?.archived == true)
        #expect(archived.first?.itemID == item.id)
        #expect(try await client.archivedMessages(id) == [item])
        #expect(await agent.resumes.count == 1)
    }

    @Test func sessionFactsKeepReportedContextAndFollowTheSessionFile() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let claude = ClaudeRuntime(binary: "", environment: ["CLAUDE_CONFIG_DIR": directory.appending(path: "claude").path])
        let engine = SessionEngine(file: file, savedSessions: SavedSessions(claude: claude, codexHome: directory, geminiHome: directory)) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let source = UUID().uuidString.lowercased()
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: source)).selected)
        _ = try await wait(engine, id, "idle")
        var details = SessionStatus()
        details.currentDirectory = "/project/linked"
        details.contextTokens = 90
        details.contextWindowSize = 100
        details.contextModel = "claude-opus-5-6[1m]"
        await agent.publish([.details(details), .conversation(.upsert([.init(id: "a", content: .assistantText("In Flock"))])), .status(.done)])
        _ = try await wait(engine, id, "done")
        let catalog = try await engine.snapshot()
        #expect(catalog.shellSnapshot.pane(.init(rawValue: id))?.foregroundCWD == "/project/linked")
        #expect(catalog.session(id)?.directory == folder)
        #expect(try file.load()?.sessionFolders == nil)
        #expect(try await engine.perform(.sessionFacts(nil)).facts?.issue?.contains("session file not found") == true)
        #expect(try await engine.perform(.lastExchange(id)).lastExchange == SessionPreview(request: nil, update: "In Flock"))

        let project = directory.appending(path: "claude/projects/-tmp")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data((#"{"type":"assistant","uuid":"r","timestamp":"2026-12-22T10:00:00Z","message":{"id":"m","model":"claude-opus-5-6","content":[{"type":"text","text":"Outside"}],"usage":{"input_tokens":40}}}"# + "\n").utf8)
            .write(to: project.appending(path: source + ".jsonl"))
        let report = try #require(try await engine.perform(.sessionFacts(id)).facts)
        #expect(report.issue == nil)
        #expect(report.facts.keys.sorted() == [id])
        #expect(report.facts[id]?.contextTokens == 40)
        #expect(report.facts[id]?.contextWindow == 100)
        #expect(try await engine.perform(.lastExchange(id)).lastExchange == SessionPreview(request: nil, update: "Outside"))
        let prompt = ConversationItem(id: "q", content: .userPrompt(.init(parts: [.typed("Go on")])))
        await agent.publish([.conversation(.upsert([prompt, .init(id: "r", content: .assistantText("Outside"))])), .status(.idle)])
        _ = try await wait(engine, id, "idle")
        #expect(try await engine.perform(.lastExchange(id)).lastExchange == SessionPreview(request: "Go on", update: "Outside"))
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
        #expect(saved.session(fresh)?.startedAt != nil)
        #expect(saved.session(fresh)?.notes == nil)
        #expect(saved.session(fresh)?.hasSent == false)
        #expect(saved.session(fresh)?.name == Provider.codex.name)
        #expect(saved.workspaces.first?.sessions.first?.id == fresh)
    }

    private func reloadable(_ agents: [TestAgent], provider: Provider = .claude,
                            mode: String = "plan", trust: ClaudeTrust? = nil, terminals: any HandoffTerminals = CoreHandoffTerminals()) async throws -> (SessionEngine, String) {
        let remaining = OSAllocatedUnfairLock(initialState: agents)
        let engine = SessionEngine(file: file, claudeTrust: trust, terminals: terminals) { _ in remaining.withLock { $0.removeFirst() } }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: provider,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.reload(id)) }
        var details = SessionStatus()
        details.settings = [
            AgentSetting(id: .model, label: "Model", current: "sonnet"),
            AgentSetting(id: .effort, label: "Effort", current: "high"),
            AgentSetting(id: .mode, label: "Mode", current: mode),
        ]
        await agents[0].publish([.details(details)])
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "No"))
        _ = try await wait(engine, id, "done")
        return (engine, id)
    }

    @Test func renewedClaudeTrustPreservesReloadSettings() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trust = ClaudeTrust(url: directory.appending(path: "trust.json"))
        let folder = try ClaudeFolder(FileManager.default.temporaryDirectory.path)
        try trust.grant(folder)
        let new = TestAgent()
        let (engine, id) = try await reloadable([TestAgent(), new], trust: trust)
        try FileManager.default.removeItem(at: trust.url)
        _ = try await engine.perform(.reload(id))
        #expect(await engine.state.session(id)?.pendingClaudeTrust == folder)
        _ = try await engine.perform(.trustClaudeFolder(session: id, folder: folder))
        _ = try await wait(engine, id, "idle")
        #expect(await new.prepared?.model == "sonnet")
        #expect(await new.prepared?.effort == "high")
        #expect(await new.modes == ["plan"])
    }

    @Test func handoffEnvironmentReplacesStaleHomesWithoutForwardingCredentials() {
        let resume = CLIResume(provider: .codex, directory: "/folder", sessionID: "id with spaces")
        let command = resume.program(executable: "/opt/bin/codex", environment: [
            "HOME": "/user", "CODEX_HOME": "/user/one two", "SECRET": "private",
        ])
        #expect(command == [
            "/usr/bin/env", "-u", "CLAUDECODE", "-u", "CLAUDE_CONFIG_DIR", "-u", "GEMINI_CLI_HOME",
            "HOME=/user", "CODEX_HOME=/user/one two", "/opt/bin/codex", "resume", "id with spaces",
        ])
    }

    @Test(arguments: [Provider.claude, .codex, .antigravity])
    func handoffResumesOnlyAfterTheCLIExits(_ provider: Provider) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TestAgent(), new = TestAgent()
        let terminals = FakeTerminals(file)
        let (engine, id) = try await reloadable([old, new], provider: provider, terminals: terminals)
        _ = try await engine.perform(.handoff(id))
        let launched = try #require(terminals.state.withLock { $0.launch })
        let arguments: [String] = switch provider {
        case .claude: ["--resume", "agent-session"]
        case .codex: ["resume", "agent-session"]
        default: ["--conversation", "agent-session"]
        }
        #expect(launched.provider == provider)
        #expect(launched.arguments == arguments)
        #expect(launched.directory == FileManager.default.temporaryDirectory.path)
        #expect(await old.stops == 1)
        #expect(await old.unloads == 0)
        #expect(try await engine.snapshot().session(id)?.handoffTerminalID != nil)
        #expect(try await engine.perform(.discover).catalog?.workspaces.isEmpty == true)
        for command in [FlockCommand.handoff(id), .archive(id), .resume(id), .send(session: id, text: "busy")] {
            await #expect(throws: (any Error).self) { try await engine.perform(command) }
        }
        #expect(await new.resumes.isEmpty)
        terminals.state.withLock { $0.name = nil }
        let returned = try #require(try await engine.perform(.catalog).catalog?.session(id))
        #expect(returned.handoffTerminalID == nil)
        _ = try await wait(engine, id, "idle")
        #expect(await new.resumes == ["agent-session"])
        #expect(try file.load()?.session(id)?.handoffTerminalID == nil)
    }

    @Test(arguments: [true, false])
    func recoveryCannotStartChatOverLiveCLI(missing: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminals = FakeTerminals(file)
        let (engine, id) = try await reloadable([TestAgent()], terminals: terminals)
        let url = directory.appending(path: "state.json")
        let older = RecoveryFile<Catalog>(url: url, version: 1)
        #expect(try older.load()?.session(id) != nil)
        _ = try await engine.perform(.handoff(id))
        #expect(throws: (any Error).self) { try older.load() }
        await engine.stopAgents()
        if missing { try FileManager.default.removeItem(at: url) }
        else { try Data("{".utf8).write(to: url) }
        #expect(throws: (any Error).self) { try older.load() }
        let agent = TestAgent()
        let restored = SessionEngine(file: file, terminals: terminals) { _ in agent }
        #expect(try await restored.snapshot().session(id)?.handoffTerminalID != nil)
        #expect(await agent.resumes.isEmpty)
        terminals.state.withLock { $0.name = nil }
        _ = try await restored.snapshot()
        _ = try await wait(restored, id, "idle")
        #expect(try older.load()?.session(id)?.sessionID == "agent-session")
    }

    @Test(arguments: [0, 42])
    func handoffReportsFailedExitAndCleansOnlyTheOwnedTerminal(_ code: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminals = FakeTerminals(file)
        let next = TestAgent()
        let (engine, id) = try await reloadable([TestAgent(), next], terminals: terminals)
        _ = try await engine.perform(.handoff(id))
        let name = try #require(terminals.state.withLock { $0.name })
        let rows = try JSONDecoder().decode(CoreTerminals.self, from: Data("""
            {"terminals":[{"address":"t1","name":"\(name)","state":"finished","exit_code":\(code),"reason":"exited"},
                          {"address":"t2","name":"flock-unrelated","state":"finished","exit_code":25}]}
            """.utf8))
        terminals.state.withLock {
            $0.finished = rows.terminals
            $0.name = nil
        }
        let result = try #require(try await engine.perform(.catalog).catalog)
        #expect(result.session(id)?.handoffTerminalID == nil)
        #expect(terminals.state.withLock { $0.removed } == ["t1"])
        _ = try await wait(engine, id, "idle")
        if code == 0 {
            #expect(result.handoffWarnings?[id] == nil)
            #expect(await next.modes.isEmpty)
        } else {
            #expect(result.handoffWarnings?[id]?.contains("42") == true)
            #expect(await next.modes == ["plan"])
        }
        #expect(try file.load()?.handoffWarnings == nil)
    }

    @Test func handoffSurvivesServiceRestartAndUnavailableTerminalServer() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminals = FakeTerminals(file)
        let (engine, id) = try await reloadable([TestAgent()], terminals: terminals)
        _ = try await engine.perform(.handoff(id))
        await engine.stopAgents()
        var saved = try #require(try file.load())
        try saved.update(id) { $0.terminalEnvironment = ["HC_SESSION": "original"] }
        try file.save(saved)
        let new = TestAgent()
        let restored = SessionEngine(file: file, terminals: terminals) { _ in new }
        terminals.state.withLock { $0.failListing = true }
        let unavailable = try await restored.snapshot()
        #expect(unavailable.session(id)?.handoffTerminalID != nil)
        #expect(unavailable.handoffWarnings?[id]?.contains("listing failed") == true)
        #expect(terminals.state.withLock { $0.endpoints } == ["HC_SESSION": "original"])
        terminals.state.withLock { $0.failListing = false }
        let recovered = try await restored.snapshot()
        #expect(recovered.session(id)?.handoffTerminalID != nil)
        #expect(recovered.handoffWarnings?[id] == nil)
        #expect(await new.resumes.isEmpty)
        terminals.state.withLock { $0.name = nil }
        _ = try await restored.snapshot()
        _ = try await wait(restored, id, "idle")
        #expect(await new.resumes == ["agent-session"])
    }

    @Test func handoffFailureReopensChatUnlessOwnershipIsUnknown() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TestAgent(), new = TestAgent()
        let terminals = FakeTerminals(file)
        let (engine, id) = try await reloadable([old, new], terminals: terminals)
        terminals.state.withLock { $0.missingExecutable = true }
        await #expect(throws: RuntimeError.self) { try await engine.perform(.handoff(id)) }
        #expect(await old.stops == 0)
        terminals.state.withLock {
            $0.missingExecutable = false
            $0.failLaunch = true
        }
        await #expect(throws: RuntimeError.self) { try await engine.perform(.handoff(id)) }
        _ = try await wait(engine, id, "idle")
        #expect(await new.resumes == ["agent-session"])
        #expect(await new.prepared?.model == "sonnet")
        #expect(await new.prepared?.effort == "high")
        #expect(await new.modes == ["plan"])
        terminals.state.withLock { $0.failListing = true }
        await #expect(throws: RuntimeError.self) { try await engine.perform(.handoff(id)) }
        #expect(try await engine.snapshot().session(id)?.handoffTerminalID != nil)
    }

    @Test func handoffRejectsQueuedAndUnsavedConversations() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TestAgent()
        let terminals = FakeTerminals(file)
        let (engine, id) = try await reloadable([old], terminals: terminals)
        await engine.applyAgentEvent(.conversation(.queuedPrompts([.init(id: "q", text: "later")])), for: id)
        await #expect(throws: RuntimeError.self) { try await engine.perform(.handoff(id)) }
        #expect(await old.stops == 0)
        var session = try #require(await engine.state.session(id))
        session.hasSent = false
        #expect(!session.canHandoff)
        session.hasSent = true
        session.status = "blocked"
        #expect(!session.canHandoff)
        session.status = "idle"
        session.pendingFork = ForkSettings([])
        #expect(!session.canHandoff)
        session.pendingFork = nil
        session.sessionID = "--help"
        #expect(!session.canHandoff)
    }

    @Test func reloadResumesWithTheSessionSettings() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TestAgent(), new = TestAgent()
        let (engine, id) = try await reloadable([old, new])
        _ = try await engine.perform(.reload(id))
        _ = try await wait(engine, id, "idle")
        #expect(await old.stops == 1)
        #expect(await new.resumes == ["agent-session"])
        #expect(await new.prepared?.model == "sonnet")
        #expect(await new.prepared?.effort == "high")
        #expect(await new.modes == ["plan"])
        _ = try await engine.perform(.send(session: id, text: "next"))
        #expect(await new.prompts == ["next"])
    }

    @Test func reloadRecordsTheSettingsOfTheNewProcess() async throws {
        let folder = directory.appending(path: "project")
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = folder.appending(path: ".claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"autoCompactWindow":200000}"#.utf8).write(to: settings)
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder.path)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder.path, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        func window() async throws -> String? {
            try await engine.perform(.catalog).catalog?.session(id)?.loadedSettings?["autoCompactWindow"]
        }
        #expect(try await window() == "200000")
        try Data(#"{"autoCompactWindow":300000}"#.utf8).write(to: settings)
        #expect(try await window() == "200000")
        _ = try await engine.perform(.reload(id))
        #expect(try await window() == "300000")
    }

    @Test func reloadDisconnectsWhenTheModeIsNotRestored() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (engine, id) = try await reloadable([TestAgent(), TestAgent()], mode: "rejected")
        _ = try await engine.perform(.reload(id))
        _ = try await wait(engine, id, "disconnected")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.send(session: id, text: "next")) }
    }

    @Test func reloadKeepsRunningBackgroundCommands() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let (engine, id) = try await reloadable([agent])
        await agent.publish([.conversation(.backgroundShells([BackgroundShell(id: "shell", entryID: "shell", title: "Server")])),
                             .status(.idle)])
        _ = try await wait(engine, id, "idle")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.reload(id)) }
        #expect(await agent.stops == 0)
    }

    @Test func reloadUnloadsACodexThreadAndKeepsItsSettings() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = TestAgent(), new = TestAgent()
        let (engine, id) = try await reloadable([old, new], provider: .codex)
        await old.setUnloadFailure("Codex is busy")
        await #expect(throws: RuntimeError.self) { try await engine.perform(.reload(id)) }
        #expect(await old.stops == 0)
        await old.setUnloadFailure(nil)
        _ = try await engine.perform(.reload(id))
        _ = try await wait(engine, id, "idle")
        #expect(await old.unloads == 1)
        #expect(await old.stops == 1)
        #expect(await new.resumes == ["agent-session"])
        #expect(await new.modes.isEmpty)
    }

    @Test func codexSettingsAreRecordedOnlyWhenTheThreadLoads() async throws {
        let folder = directory.appending(path: "project")
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = folder.appending(path: ".codex/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: true)
        try Data("model_auto_compact_token_limit = 100\n".utf8).write(to: config)
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder.path)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .codex,
                                                               directory: folder.path, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        #expect(try await engine.perform(.catalog).catalog?.session(id)?.loadedSettings == nil)
        await agent.publish([.settingsLoaded, .status(.working)])
        _ = try await wait(engine, id, "working")
        #expect(try file.load()?.session(id)?.loadedSettings == ["model_auto_compact_token_limit": "100"])
    }

    @Test func reloadRejectsAgentsWithoutReloadableSettings() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let (engine, id) = try await reloadable([agent], provider: .antigravity)
        await #expect(throws: RuntimeError.self) { try await engine.perform(.reload(id)) }
        #expect(await agent.stops == 0)
    }

    @Test func normalizesTitlesWithoutClipping() {
        #expect(SessionTitleGenerator.normalizedTitle("  **Fix\nsidebar lag.** ") == "Fix sidebar lag")
        #expect(SessionTitleGenerator.normalizedTitle("   ") == nil)
        #expect(SessionTitleGenerator.normalizedTitle("Investigate missing session titles in the Mac app") ==
                "Investigate missing session titles in the Mac app")
        #expect(SessionTitleGenerator.normalizedTitle(String(repeating: "👩🏽‍💻", count: 80))?.count == 80)
    }

    @Test func acceptsTwelveWordTitleWithoutRetry() async throws {
        let title = "Restore the selected session after waking the Mac from a long sleep"
        let result = try await SessionTitleGenerator.requestTitle("Conversation") { request in
            #expect(request == "Conversation")
            return title
        }
        #expect(result == title)
    }

    @Test func retriesLongTitleWithShorteningRequest() async throws {
        let result = try await SessionTitleGenerator.requestTitle("Conversation") { request in
            request == "Conversation" ? String(repeating: "word\n", count: 13) : "Restore session selection"
        }
        #expect(result == "Restore session selection")
    }

    @Test func rejectsSecondLongTitle() async {
        var attempts = 0
        await #expect(throws: RuntimeError.self) {
            _ = try await SessionTitleGenerator.requestTitle("Conversation") { _ in
                attempts += 1
                return String(repeating: "word ", count: 13)
            }
        }
        #expect(attempts == 2)
    }

    @Test func preservesFallbackTitleInSavedAndLiveSessions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let prompt = "**Task: Stop when invoked**\nresolve pending requests before exit\n\nFurther details"
        let name = "Task: Stop when invoked** resolve pending requests before exit"
        let engine = SessionEngine(file: file, generateTitle: { _ in nil }) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Session 1", provider: .codex,
                                                               directory: folder, resume: "existing")).selected)
        _ = try await wait(engine, id, "idle")
        let first = ConversationItem(id: "1", content: .userPrompt(.init(parts: [.typed(prompt)])))
        await agent.publish([.conversation(.reset([first], isComplete: true)), .status(.done)])
        _ = try await wait(engine, id, "done")
        let deadline = ContinuousClock.now + .seconds(3)
        while try file.load()?.session(id)?.name != name, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try #require(try file.load())
        #expect(saved.session(id)?.name == name)
        let live = try await engine.snapshot()
        let pane = try #require(live.shellSnapshot.panes.first { $0.id.rawValue == id })
        #expect(pane.label == name)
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

    @Test func regeneratesTitleFromConversationWithoutSendingAnotherPrompt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file, generateTitle: { text in
            #expect(text.contains("Investigate lag"))
            #expect(text.contains("Focus on scrolling"))
            return "**Fix scrolling lag.**"
        }) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Old title", provider: .codex,
                                                               directory: folder, resume: "existing")).selected)
        _ = try await wait(engine, id, "idle")
        let first = ConversationItem(id: "1", content: .userPrompt(.init(parts: [.typed("Investigate lag")])))
        let last = ConversationItem(id: "2", content: .userPrompt(.init(parts: [.typed("Focus on scrolling")])))
        await agent.publish([.conversation(.reset([first, last], isComplete: true)), .status(.done)])
        _ = try await wait(engine, id, "done")
        _ = try await engine.perform(.generateTitle(id: id))
        #expect(try file.load()?.session(id)?.name == "Fix scrolling lag")
        #expect(await agent.renames == ["Fix scrolling lag"])
        #expect(await agent.prompts.isEmpty)
    }

    @Test(arguments: [false, true]) func manualRenameWinsDuringTitleGeneration(explicit: Bool) async throws {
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
        let id = try #require(try await engine.perform(.create(workspace: space, name: explicit ? "Existing title" : "Claude Code", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        let first = ConversationItem(id: "1", content: .userPrompt(.init(parts: [.typed("Fix the parser")])))
        await agent.publish([.conversation(.reset([], isComplete: true)), .conversation(.upsert([first]))])
        await agent.publish([.status(.done)])
        _ = try await wait(engine, id, "done")
        let request = Task {
            if explicit { _ = try await engine.perform(.generateTitle(id: id)) }
        }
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
        if explicit {
            await #expect(throws: RuntimeError.self) { try await request.value }
        }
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
        let preview = try await engine.perform(.activity(session: id, scope: .preview, generate: false))
        #expect(preview.chat == nil)
        #expect(preview.activity?.preview.blocking == "Continue?")
        #expect(preview.activity?.preview.update == "AB")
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

    /// A session with a prompt in progress, reopened by a new service after its agent exited with the old one.
    private func restartDuringTurn(downtime change: (inout Catalog.Session) -> Void = { _ in }) async throws -> (engine: SessionEngine, agent: TestAgent, id: String) {
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        #expect(try await engine.snapshot().interruptedSessions.isEmpty)
        await agent.publish([.failure("Exited")])
        _ = try await wait(engine, id, "disconnected")
        var saved = try #require(try file.load())
        try saved.update(id, change)
        try file.saveCatalog(saved)
        let resumed = TestAgent()
        let restored = SessionEngine(file: file) { _ in resumed }
        try await restored.restore()
        _ = try await wait(restored, id, "idle")
        return (restored, resumed, id)
    }

    @Test func continuesTurnInterruptedByServiceStopOnlyOnRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (engine, agent, id) = try await restartDuringTurn()
        #expect(try await engine.snapshot().interruptedSessions.map(\.session.id) == [id])
        #expect(await agent.prompts.isEmpty)
        _ = try await engine.perform(.continueInterrupted(id))
        _ = try await wait(engine, id, "blocked")
        #expect(await agent.prompts == [SessionEngine.continuationPrompt])
        await #expect(throws: RuntimeError.self) { try await engine.perform(.continueInterrupted(id)) }
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        _ = try await wait(engine, id, "done")

        let next = SessionEngine(file: file) { _ in TestAgent() }
        try await next.restore()
        _ = try await wait(next, id, "idle")
        #expect(try await next.snapshot().interruptedSessions.isEmpty)
    }

    @Test func stoppingAgentsKeepsTheOfferToContinueTheirTurns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .claude,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        await engine.stopAgents()
        #expect(await agent.stops == 1)
        let next = SessionEngine(file: file) { _ in TestAgent() }
        try await next.restore()
        _ = try await wait(next, id, "idle")
        #expect(try await next.snapshot().interruptedSessions.map(\.session.id) == [id])
    }

    @Test func interruptedStatusFallsBackToTheLastActivity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // An older catalog has no recorded time.
        let (engine, agent, id) = try await restartDuringTurn { $0.turnActivity = nil }
        #expect(try await engine.perform(.cutOffStatuses).statuses?[id]?.idleSince == nil)
        let last = Date(timeIntervalSince1970: 1_000)
        var details = SessionStatus()
        details.contextTokens = 84_300
        await agent.publish([.details(details), .conversation(.reset([
            .init(id: "prompt", timestamp: last, content: .assistantText("Checking")),
            .init(id: "partial", content: .assistantText("Reading")),
            .init(id: "notice", timestamp: Date(), content: .notice(.init(kind: .info, text: "Reconnected"))),
        ], isComplete: true)), .identity("synced")])
        let deadline = ContinuousClock.now + .seconds(3)
        while try await engine.snapshot().session(id)?.sessionID != "synced" {
            guard ContinuousClock.now < deadline else { throw RuntimeError("Details did not arrive") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let status = try #require(try await engine.perform(.cutOffStatuses).statuses?[id])
        #expect(status.contextTokens == 84_300)
        #expect(status.idleSince == last)
    }

    /// The history of Antigravity has no timestamps.
    @Test func interruptedTurnKeepsTheRecordedTimeOfItsActivity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let last = Date(timeIntervalSinceNow: -7_200)
        let (engine, agent, id) = try await restartDuringTurn { $0.turnActivity = last }
        await agent.publish([.conversation(.upsert([.init(id: "replayed", content: .assistantText("Checking"))])), .identity("synced")])
        _ = try await waitForItem(engine, id, "replayed")
        func recorded(_ engine: SessionEngine) async throws -> TimeInterval? {
            try await engine.perform(.cutOffStatuses).statuses?[id]?.idleSince?.timeIntervalSince(last)
        }
        #expect(abs(try #require(try await recorded(engine))) < 1)
        // Neither the stop of the service nor another restart is an activity.
        await engine.stopAgents()
        let next = SessionEngine(file: file) { _ in TestAgent() }
        try await next.restore()
        _ = try await wait(next, id, "idle")
        #expect(abs(try #require(try await recorded(next))) < 1)
        _ = try await next.perform(.dismissInterrupted([id]))
        #expect(try file.load()?.session(id)?.turnActivity == nil)
    }

    /// A prompt the agent never took used no prompt cache.
    @Test(arguments: [false, true]) func rejectedPromptKeepsTheTimeOfTheInterruptedTurn(agentExits: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let last = Date(timeIntervalSinceNow: -7_200)
        let (engine, agent, id) = try await restartDuringTurn { $0.turnActivity = last }
        if agentExits { await agent.setExitOnReject() }
        await #expect(throws: RuntimeError.self) { try await engine.perform(.send(session: id, text: "reject")) }
        _ = try await wait(engine, id, agentExits ? "disconnected" : "idle")
        let session = try #require(try file.load()?.session(id))
        #expect(session.turn != nil)
        #expect(abs(try #require(session.turnActivity).timeIntervalSince(last)) < 1)
    }

    @Test func onlyAPromptThatStartsATurnCountsAsActivity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (engine, agent, id) = try await restartDuringTurn { $0.turnActivity = Date(timeIntervalSinceNow: -7_200) }
        let file = file, saved = Mutex<[Date?]>([])
        // The service can crash before the first output of the turn.
        await agent.setDuringSubmit { saved.withLock { $0.append(try? file.load()?.session(id)?.turnActivity) } }
        _ = try await engine.perform(.send(session: id, text: "start"))
        _ = try await wait(engine, id, "blocked")
        await agent.publish([.status(.working)])
        _ = try await engine.perform(.answer(session: id, id: "confirm", choice: "Yes"))
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        try await Task.sleep(for: .milliseconds(1_100))
        _ = try await engine.perform(.send(session: id, text: "steer"))
        let times = saved.withLock { $0 }
        let start = try #require(times.first ?? nil), steer = try #require(times.last ?? nil)
        #expect(times.count == 2 && abs(start.timeIntervalSinceNow) < 60)
        #expect(steer.timeIntervalSince(start) < 1)
    }

    @Test func turnActivityIsSavedOnStopAndOnlyRarelyDuringATurn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = TestAgent()
        let engine = SessionEngine(file: file) { _ in agent }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: "Review", provider: .antigravity,
                                                               directory: folder, resume: nil)).selected)
        _ = try await wait(engine, id, "idle")
        _ = try await engine.perform(.send(session: id, text: "question"))
        _ = try await wait(engine, id, "blocked")
        func saved() throws -> Date { try #require(try file.load()?.session(id)?.turnActivity) }
        func output(_ id: String) -> AgentEvent { .conversation(.upsert([.init(id: id, content: .assistantText("Reading"))])) }
        let start = try saved()
        #expect(abs(start.timeIntervalSinceNow) < 60)

        try await Task.sleep(for: .milliseconds(1_100))
        await engine.applyAgentEvent(output("first"), for: id)
        #expect(try saved() == start)
        await engine.setTurnActivityLag(1)
        await engine.applyAgentEvent(output("second"), for: id)
        let late = try saved()
        #expect(late > start)

        await engine.setTurnActivityLag(300)
        try await Task.sleep(for: .milliseconds(100))
        await engine.applyAgentEvent(output("third"), for: id)
        #expect(try saved() == late)
        await engine.stopAgents()
        #expect(try saved() > late)
    }

    @Test func interruptedTurnSurvivesAnotherRestartUntilDismissed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (_, _, id) = try await restartDuringTurn()
        let second = SessionEngine(file: file) { _ in TestAgent() }
        try await second.restore()
        _ = try await wait(second, id, "idle")
        #expect(try await second.snapshot().interruptedSessions.map(\.session.id) == [id])
        _ = try await second.perform(.dismissInterrupted([id]))
        #expect(try await second.snapshot().interruptedSessions.isEmpty)
        #expect(try file.load()?.interruptedSessions.isEmpty == true)
    }

    @Test func turnThatOutlivedTheServiceIsNotInterrupted() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (engine, agent, id) = try await restartDuringTurn()
        await agent.publish([.status(.working)])
        _ = try await wait(engine, id, "working")
        #expect(try await engine.snapshot().interruptedSessions.isEmpty)
        await agent.publish([.conversation(.reset([
            .init(id: "reply", content: .assistantText("Finished")), .init(id: "end", content: .turnEnded(.init())),
        ], isComplete: true)), .status(.done)])
        _ = try await wait(engine, id, "done")
        #expect(try await engine.snapshot().interruptedSessions.isEmpty)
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

    @Test func archiveSelectionRequiresEverySessionToBeReady() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SessionEngine(file: file) { _ in TestAgent() }
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        func create(_ name: String) async throws -> String {
            let id = try #require(try await engine.perform(.create(workspace: space, name: name, provider: .codex,
                                                                   directory: folder, resume: nil)).selected)
            _ = try await wait(engine, id, "idle")
            return id
        }
        let first = try await create("First")
        let second = try await create("Second")
        let other = try await create("Other")
        _ = try await engine.perform(.send(session: second, text: "question"))
        _ = try await wait(engine, second, "blocked")
        let command = FlockCommand.archiveSessions([first, second])
        await #expect(throws: RuntimeError.self) { try await engine.perform(command) }
        #expect(try file.load()?.session(first)?.archived != true)
        _ = try await engine.perform(.answer(session: second, id: "confirm", choice: "No"))
        _ = try await wait(engine, second, "done")
        let catalog = try #require(try await engine.perform(command).catalog)
        #expect(catalog.archivedSessions.map(\.session.id) == [second, first])
        #expect(catalog.session(other)?.archived != true)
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
