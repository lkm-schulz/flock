import AgentKit
import CodexKit
@testable import FlockKit
import Foundation
import Synchronization
import Testing

/// Signals and requests in the order in which the agents get them.
private final class Journal: Sendable {
    private let state = Mutex<[String]>([])
    var entries: [String] { state.withLock { $0 } }
    func add(_ entry: String) { state.withLock { $0.append(entry) } }
}

private final class FakeSuspension: ProcessSuspending {
    let journal: Journal
    private let suspended = Mutex<Set<ProcessGroup>>([])
    init(_ journal: Journal) { self.journal = journal }

    private func name(_ group: ProcessGroup) -> String { if case .session = group { "claude" } else { "codex" } }
    func isSuspended(_ group: ProcessGroup) -> Bool { suspended.withLock { $0.contains(group) } }
    func suspend(_ group: ProcessGroup, _ processes: [ProcessIdentity]) {
        if suspended.withLock({ $0.insert(group).inserted }) { journal.add("suspend " + name(group)) }
    }
    func resume(_ group: ProcessGroup) {
        if suspended.withLock({ $0.remove(group) }) != nil { journal.add("resume " + name(group)) }
    }
    func terminate(_ group: ProcessGroup) {
        if suspended.withLock({ $0.remove(group) }) != nil { journal.add("terminate " + name(group)) }
    }
    func releaseLeftovers() { journal.add("release") }
}

private final class FakePower: SystemPower {
    private struct State {
        var awake = true
        var sleep: @Sendable () async -> Void = {}
        var wake: @Sendable () async -> Void = {}
    }
    private let state = Mutex(State())
    var isFullyAwake: Bool { state.withLock { $0.awake } }
    func onWillSleep(_ handler: @escaping @Sendable () async -> Void) { state.withLock { $0.sleep = handler } }
    func onFullWake(_ handler: @escaping @Sendable () async -> Void) { state.withLock { $0.wake = handler } }

    func sleep() async {
        let handler = state.withLock { $0.awake = false; return $0.sleep }
        await handler()
    }
    /// The handler of the sleep runs only after the Mac woke again.
    func sleepAndWakeAtOnce() async {
        let (sleep, wake) = state.withLock { ($0.sleep, $0.wake) }
        await sleep()
        await wake()
    }
    func setAwake() { state.withLock { $0.awake = true } }
    func wake() async {
        let handler = state.withLock { $0.awake = true; return $0.wake }
        await handler()
    }
}

private actor FakeAgent: AgentRuntime {
    private var shared = false
    private var journal = Journal()
    private var emit: @Sendable (AgentEvent) -> Void = { _ in }
    private var answersInterrupt = true
    private enum Fault { case unpausable, rejectsWrites, blocksWrites }
    private var fault: Fault?
    private(set) var started = false

    init() {}
    init(_ provider: Provider, _ journal: Journal) {
        shared = provider == .codex
        self.journal = journal
    }

    func ignoreInterrupts() { answersInterrupt = false }
    func refusePause() { fault = .unpausable }
    func rejectWrites() { fault = .rejectsWrites }
    /// Like a runtime that waits for a suspended agent to read earlier input.
    func blockWrites() { fault = .blocksWrites }
    func acceptWrites() { fault = nil }
    func publish(_ events: AgentEvent...) { events.forEach(emit) }

    func start(directory: String, resume: String?, emit: @escaping @Sendable (AgentEvent) -> Void) {
        started = true
        self.emit = emit
        emit(.identity(resume ?? UUID().uuidString))
        emit(.status(.idle))
    }
    func submit(_ prompt: PromptSubmission) { emit(.status(.working)) }
    func interrupt() { journal.add("interrupt") }
    func answer(id: String, choice: String) {}
    func stop() { journal.add("stop") }

    var agentProcesses: AgentProcesses {
        get throws {
            guard fault != .unpausable else { throw RuntimeError("No process") }
            return AgentProcesses(shared: shared, processes: [])
        }
    }
    func postInterrupt() async throws -> @Sendable () async throws -> Void {
        if fault == .rejectsWrites { throw RuntimeError("Write failed") }
        while fault == .blocksWrites {
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { done.resume() } }
        }
        try Task.checkCancellation()
        journal.add("interrupt")
        let answers = answersInterrupt
        return { [self] in
            guard answers else { throw RuntimeError("No answer") }
            await publish(.status(.done))
        }
    }
}

private final class Agents: Sendable {
    let started = Mutex<[Provider: [FakeAgent]]>([:])
}

struct PauseTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let journal = Journal()
    private let power = FakePower()
    private let agents = Agents()
    private var file: RecoveryFile<Catalog> { RecoveryFile(catalogAt: directory.appending(path: "state.json")) }

    private func makeEngine(peers: [URL] = []) -> SessionEngine {
        let engine = SessionEngine(file: file, suspension: FakeSuspension(journal), peerDirectories: { peers }) { [self] provider in
            let agent = FakeAgent(provider, journal)
            agents.started.withLock { $0[provider, default: []].append(agent) }
            return agent
        }
        engine.follow(power) { PromptCacheLifetime() }
        return engine
    }

    private func open(_ provider: Provider, in engine: SessionEngine, working: Bool = true) async throws -> (id: String, agent: FakeAgent) {
        let folder = FileManager.default.temporaryDirectory.path
        let space = try #require(try await engine.perform(.workspace(name: "Project", directory: folder)).selected)
        let id = try #require(try await engine.perform(.create(workspace: space, name: provider.name, provider: provider,
                                                               directory: folder, resume: nil)).selected)
        let agent = try #require(agents.started.withLock { $0[provider]?.last })
        try await status(id, "idle", in: engine)
        if working {
            _ = try await engine.perform(.send(session: id, text: "go"))
            try await status(id, "working", in: engine)
        }
        return (id, agent)
    }

    private func status(_ id: String, _ status: String, in engine: SessionEngine) async throws {
        try await eventually { try await engine.snapshot().session(id)?.status == status }
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw RuntimeError("Condition not met") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Output older than every lifetime.
    private func expireCache(_ agent: FakeAgent, _ id: String, in engine: SessionEngine) async throws {
        let old = ConversationItem(id: "old", timestamp: Date(timeIntervalSinceNow: -7200), content: .assistantText("Old"))
        await agent.publish(.conversation(.upsert([old])))
        try await eventually { await engine.sessions[id]?.lastAgentOutput != nil }
    }

    /// The turn is over, but a subagent works on.
    private func leaveSubagent(_ agent: FakeAgent, _ id: String, in engine: SessionEngine) async throws {
        let subagent = Subagent(id: "sub", entryID: "sub", description: "Explore", isBackground: true, state: .running, started: Date())
        await agent.publish(.conversation(.reset([], isComplete: true)), .conversation(.subagents([subagent])), .status(.done))
        try await status(id, "done", in: engine)
    }

    /// Wakes the Mac `hours` later.
    private func wake(_ engine: SessionEngine, after hours: Double) async {
        power.setAwake()
        await engine.wake(lifetime: PromptCacheLifetime(), now: .now + .seconds(hours * 3600))
    }

    private func signals() -> [String] { journal.entries.filter { $0 != "release" } }

    @Test func anotherInstallationPreventsSuspendingSharedAgents() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine(peers: [directory.appending(path: "Other")])
        _ = try await open(.codex, in: engine)
        _ = try await open(.claude, in: engine)
        await power.sleep()
        #expect(signals() == ["suspend claude"])
        await power.wake()
        #expect(!signals().contains("resume codex"))
    }

    @Test func resumesAllSessionsAtOnceWithinTheCacheLifetime() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine), codex = try await open(.codex, in: engine)
        _ = try await open(.claude, in: engine, working: false)
        await power.sleep()
        #expect(Set(signals()) == ["suspend claude", "suspend codex"])
        #expect(signals().count == 2)
        let asleep = try await engine.snapshot()
        #expect(asleep.session(claude.id)?.activity == .paused && asleep.session(codex.id)?.activity == .paused)
        #expect(asleep.pausedSessions.isEmpty)
        await power.wake()
        #expect(Set(signals().dropFirst(2)) == ["resume claude", "resume codex"])
        let awake = try await engine.snapshot()
        #expect(awake.session(claude.id)?.activity == .working && awake.sleptBeforeDecision == nil)
        // The saved catalog knows nothing of a pause.
        #expect(try file.load()?.session(claude.id)?.pause == nil)
    }

    @Test func oneExpiredCacheKeepsAllSessionsPaused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine), codex = try await open(.codex, in: engine)
        try await expireCache(codex.agent, codex.id, in: engine)
        await power.sleep()
        await power.wake()
        #expect(!signals().contains { $0.hasPrefix("resume") })
        let catalog = try await engine.snapshot()
        #expect(Set(catalog.pausedSessions.map(\.session.id)) == [claude.id, codex.id])
        #expect(try #require(catalog.session(codex.id)?.pause?.cachedUntil) < Date())
        #expect(try #require(catalog.session(claude.id)?.pause?.cachedUntil) > Date())
        let status = try #require(try await engine.perform(.cutOffStatuses).statuses?[codex.id])
        #expect(try #require(status.idleSince) < Date(timeIntervalSinceNow: -7000))
    }

    @Test func interruptsReachTheAgentsBeforeTheyContinue() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let kept = try await open(.codex, in: engine), stopped = try await open(.codex, in: engine)
        let claude = try await open(.claude, in: engine)
        try await expireCache(kept.agent, kept.id, in: engine)
        await power.sleep()
        await power.wake()
        await #expect(throws: RuntimeError.self) { try await engine.perform(.endPause(resume: [kept.id], stop: [])) }
        _ = try await engine.perform(.endPause(resume: [kept.id], stop: [stopped.id, claude.id]))
        let order = Array(signals().dropFirst(2))
        #expect(order.prefix(2) == ["interrupt", "interrupt"])
        #expect(Set(order.dropFirst(2)) == ["resume claude", "resume codex"])
        let catalog = try await engine.snapshot()
        #expect(catalog.pausedSessions.isEmpty && catalog.sleptBeforeDecision == nil)
        #expect(catalog.session(kept.id)?.status == "working")
        // Stopped by the user: read, and not offered as interrupted after a restart.
        #expect(catalog.session(stopped.id)?.status == "idle" && catalog.session(claude.id)?.status == "idle")
        #expect(catalog.session(stopped.id)?.turn == nil)
        _ = try await engine.perform(.send(session: stopped.id, text: "next"))
        await stopped.agent.publish(.status(.done))
        try await status(stopped.id, "done", in: engine)
    }

    @Test func failedStopStaysInThePauseWithTheReason() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await claude.agent.ignoreInterrupts()
        try await expireCache(claude.agent, claude.id, in: engine)
        await power.sleep()
        await power.wake()
        _ = try await engine.perform(.endPause(resume: [], stop: [claude.id]))
        let failed = try await engine.snapshot()
        #expect(failed.pausedSessions.map(\.session.pause?.problem) == ["No answer"])
        #expect(failed.session(claude.id)?.activity == .working)
        _ = try await engine.perform(.endPause(resume: [claude.id], stop: []))
        #expect(try await engine.snapshot().pausedSessions.isEmpty)
    }

    @Test func turnThatEndedBeforeThePauseNeedsNoDecision() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let codex = try await open(.codex, in: engine), other = try await open(.codex, in: engine)
        try await expireCache(codex.agent, codex.id, in: engine)
        await power.sleep()
        await codex.agent.publish(.status(.done))
        try await status(codex.id, "done", in: engine)
        #expect(!signals().contains("resume codex"))
        await other.agent.publish(.request(id: "confirm", prompt: "Continue?", choices: ["Yes"]))
        try await status(other.id, "blocked", in: engine)
        #expect(signals().last == "resume codex")
        await power.wake()
        #expect(try await engine.snapshot().pausedSessions.isEmpty)
    }

    @Test func sessionsWaitingForTheUserAreNotPaused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await claude.agent.publish(.request(id: "confirm", prompt: "Continue?", choices: ["Yes"]))
        try await status(claude.id, "blocked", in: engine)
        await power.sleep()
        #expect(signals().isEmpty)
    }

    @Test func suspendedAgentsRefuseRequestsInsteadOfHanging() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let codex = try await open(.codex, in: engine), idle = try await open(.codex, in: engine, working: false)
        try await expireCache(codex.agent, codex.id, in: engine)
        await power.sleep()
        await power.wake()
        for command in [FlockCommand.send(session: idle.id, text: "next"), .interrupt(codex.id), .reload(idle.id),
                        .action(session: codex.id, action: .cycleMode), .archive(codex.id)] {
            await #expect(throws: (any Error).self) { try await engine.perform(command) }
        }
        // An idle session needs nothing from the daemon to be archived.
        _ = try await engine.perform(.archive(idle.id))
        // A new session waits for the daemon.
        let space = try #require(try await engine.snapshot().openWorkspaces.first).id
        let created = try await engine.perform(.create(workspace: space, name: "New", provider: .codex,
                                                       directory: FileManager.default.temporaryDirectory.path, resume: nil))
        let id = try #require(created.selected)
        let agent = try #require(agents.started.withLock { $0[.codex]?.last })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !agent.started)
        #expect(created.catalog?.session(id)?.status == "connecting")
        _ = try await engine.perform(.endPause(resume: [codex.id], stop: []))
        try await status(id, "idle", in: engine)
    }

    @Test func secondSleepKeepsThePauseAndAddsSessions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let first = try await open(.claude, in: engine)
        try await expireCache(first.agent, first.id, in: engine)
        await power.sleep()
        await power.wake()
        let second = try await open(.claude, in: engine)
        await power.sleep()
        await #expect(throws: RuntimeError.self) { try await engine.perform(.endPause(resume: [first.id], stop: [second.id])) }
        await power.wake()
        #expect(Set(try await engine.snapshot().pausedSessions.map(\.session.id)) == [first.id, second.id])
        #expect(signals() == ["suspend claude", "suspend claude"])
    }

    @Test(arguments: [Provider.claude, .codex], [0, 1, 2])
    func closingTheLastPausedSessionEndsThePause(provider: Provider, way: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let session = try await open(provider, in: engine)
        try await expireCache(session.agent, session.id, in: engine)
        try await leaveSubagent(session.agent, session.id, in: engine)
        await power.sleep()
        await power.wake()
        let catalog = try await engine.snapshot()
        #expect(catalog.pausedSessions.map(\.session.id) == [session.id])
        let command: FlockCommand = switch way {
        case 0: .archive(session.id)
        case 1: .setClosed(workspace: try #require(catalog.openWorkspaces.first).id, closed: true)
        default: .fresh(session.id)
        }
        _ = try await engine.perform(command)
        #expect(await engine.pause.sessions.isEmpty)
        #expect(try await engine.snapshot().sleptBeforeDecision == nil)
        // Codex continues only with the interrupt of the closed session.
        #expect(signals().filter { $0 != "stop" }.suffix(2) == (provider == .codex ? ["interrupt", "resume codex"]
            : ["suspend claude", "terminate claude"]))
    }

    @Test func closingOnePausedSessionLeavesTheDecisionForTheOthers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let closed = try await open(.codex, in: engine), other = try await open(.codex, in: engine)
        try await leaveSubagent(closed.agent, closed.id, in: engine)
        await power.sleep()
        await wake(engine, after: 2)
        _ = try await engine.perform(.archive(closed.id))
        #expect(signals().last == "interrupt")
        // The daemon would drop the interrupt of a closed connection.
        #expect(!signals().contains("resume codex") && !signals().contains("stop"))
        _ = try await engine.perform(.endPause(resume: [other.id], stop: []))
        try await eventually { signals().suffix(2) == ["resume codex", "stop"] }
        #expect(try await engine.snapshot().pausedSessions.isEmpty)
    }

    @Test func decisionStaysOpenAcrossASecondSleep() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await power.sleep()
        await wake(engine, after: 2)
        let first = try #require(try await engine.snapshot().pausedSessions.first?.session.pause)
        await power.sleep()
        await power.wake()
        let paused = try await engine.snapshot().pausedSessions
        #expect(paused.map(\.session.id) == [claude.id])
        #expect(paused.first?.session.pause == first)
        #expect(signals() == ["suspend claude"])
    }

    @Test(arguments: [false, true])
    func promptDuringATurnKeepsTheAgeOfTheCache(hasOutput: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        if hasOutput { try await expireCache(claude.agent, claude.id, in: engine) }
        let use = await engine.sessions[claude.id]?.lastCacheUse
        #expect(use != nil)
        _ = try await engine.perform(.send(session: claude.id, text: "and this"))
        #expect(await engine.sessions[claude.id]?.lastCacheUse == use)
        await power.sleep()
        if hasOutput { await power.wake() } else { await wake(engine, after: 2) }
        #expect(try await engine.snapshot().pausedSessions.count == 1)
    }

    @Test func unknownAgeOfTheCacheNeedsADecision() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine, working: false)
        // A turn the agent started by itself.
        await claude.agent.publish(.status(.working))
        try await status(claude.id, "working", in: engine)
        await power.sleep()
        await power.wake()
        let pause = try #require(try await engine.snapshot().pausedSessions.first?.session.pause)
        #expect(pause.idleSince == nil)
        #expect(try #require(pause.cachedUntil) < Date())
    }

    @Test(arguments: [true, false])
    func subagentsCountAsWorkUnlessTheyBelongToAnEarlierProcess(live: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        if live { try await leaveSubagent(claude.agent, claude.id, in: engine) } else {
            let old = Subagent(id: "sub", entryID: "sub", description: "Explore", isBackground: true, state: .running,
                               started: Date(timeIntervalSinceNow: -3600))
            await claude.agent.publish(.conversation(.reset([], isComplete: true)), .conversation(.subagents([old])), .status(.done))
            try await status(claude.id, "done", in: engine)
        }
        await power.sleep()
        #expect(signals() == (live ? ["suspend claude"] : []))
    }

    @Test func sessionThatCannotBePausedTellsTheReasonAfterTheWake() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await claude.agent.publish(.conversation(.reset([], isComplete: true)))
        await claude.agent.refusePause()
        func notices() async throws -> [String] {
            try await engine.perform(.chat(session: claude.id, revision: nil)).chat?.conversation?.items.compactMap {
                if case .notice(let notice) = $0.content { notice.text } else { nil }
            } ?? []
        }
        await power.sleep()
        #expect(try await notices().isEmpty && signals().isEmpty)
        await power.wake()
        #expect(try await notices() == ["Couldn’t pause this session during sleep: No process"])
        await power.sleepAndWakeAtOnce()
        #expect(try await notices().count == 1)
    }

    @Test(arguments: [false, true])
    func unwrittenInterruptKeepsTheAgentSuspended(blocked: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        let codex = try await open(.codex, in: engine), other = try await open(.codex, in: engine)
        if blocked { await codex.agent.blockWrites() } else { await codex.agent.rejectWrites() }
        await power.sleep()
        await wake(engine, after: 2)
        let start = ContinuousClock.now
        _ = try await engine.perform(.endPause(resume: [claude.id, other.id], stop: [codex.id]))
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(signals().contains("resume claude") && !signals().contains("resume codex"))
        let failed = try await engine.snapshot()
        #expect(Set(failed.pausedSessions.map(\.session.id)) == [codex.id, other.id])
        #expect(failed.session(codex.id)?.pause?.problem == (blocked ? "The agent doesn’t accept requests" : "Write failed"))
        #expect(failed.session(codex.id)?.activity == .paused)
        #expect(failed.session(other.id)?.pause?.problem == nil)
        await codex.agent.acceptWrites()
        _ = try await engine.perform(.endPause(resume: [other.id], stop: [codex.id]))
        #expect(signals().suffix(2) == ["interrupt", "resume codex"])
        #expect(try await engine.snapshot().pausedSessions.isEmpty)
    }

    @Test func serviceStopInterruptsAgainAfterAFailedWrite() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let codex = try await open(.codex, in: engine)
        await codex.agent.blockWrites()
        await power.sleep()
        async let stop: Void = engine.stopAgents()
        try await eventually { signals().contains("resume codex") }
        await codex.agent.acceptWrites()
        await stop
        let entries = signals()
        #expect(try #require(entries.lastIndex(of: "interrupt")) > #require(entries.firstIndex(of: "resume codex")))
    }

    @Test func sessionMarkedUnreadAfterTheStopStaysUnread() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await power.sleep()
        await wake(engine, after: 2)
        _ = try await engine.perform(.endPause(resume: [], stop: [claude.id]))
        try await status(claude.id, "idle", in: engine)
        _ = try await engine.perform(.unseen(claude.id))
        await claude.agent.publish(.idleWithHistory, .message(role: "system", text: "late"))
        try await eventually { await engine.sessions[claude.id]?.chat.messages.contains { $0.text == "late" } == true }
        #expect(try await engine.snapshot().session(claude.id)?.status == "done")
    }

    @Test func subagentTranscriptIsUnavailableDuringThePause() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine)
        await power.sleep()
        let subagent = Subagent(id: "sub", entryID: "sub", description: "", isBackground: true, state: .completed)
        // Nil tells the reader to ask again; an empty list would count as the transcript.
        #expect(try await engine.perform(.action(session: claude.id, action: .subagent(subagent))).items == nil)
    }

    @Test func lateSleepHandlerDoesNotPauseAnAwakeMac() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        _ = try await open(.claude, in: engine)
        await power.sleepAndWakeAtOnce()
        #expect(signals().isEmpty)
    }

    @Test func stoppingTheServiceReleasesPausedAgentsAndOffersTheirTurns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = makeEngine()
        let claude = try await open(.claude, in: engine), codex = try await open(.codex, in: engine)
        await power.sleep()
        await engine.stopAgents()
        #expect(signals().filter { $0 != "stop" }.dropFirst(2) == ["interrupt", "resume codex", "terminate claude"])
        let next = makeEngine()
        try await next.restore()
        for id in [claude.id, codex.id] { try await status(id, "idle", in: next) }
        #expect(Set(try await next.snapshot().interruptedSessions.map(\.session.id)) == [claude.id, codex.id])
        #expect(journal.entries.last { $0 == "release" } != nil)
    }
}

/// `SignalSuspension` with processes of the test.
struct ProcessSuspensionTests {
    private let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/suspended.json")

    private func child() throws -> (process: Process, identity: ProcessIdentity) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return (process, try #require(ProcessIdentity(running: process.processIdentifier)))
    }

    private func isStopped(_ process: Process) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == UInt32(SSTOP)
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func nextServiceReleasesWhatTheLastOneLeft() async throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let codex = try child(), claude = try child()
        defer { [codex, claude].forEach { kill($0.process.processIdentifier, SIGKILL) } }
        let crashed = SignalSuspension(file: file)
        try crashed.suspend(.codex, [codex.identity])
        try crashed.suspend(.session("a"), [claude.identity])
        #expect(try await eventually { isStopped(codex.process) && isStopped(claude.process) })
        let next = SignalSuspension(file: file)
        next.releaseLeftovers()
        #expect(try await eventually { !isStopped(codex.process) && !claude.process.isRunning })
        #expect(codex.process.isRunning)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        next.releaseLeftovers()
    }

    @Test func outdatedRecordEndsNoRunningProcess() async throws {
        let folder = file.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let claude = try child()
        defer { kill(claude.process.processIdentifier, SIGKILL) }
        let suspension = SignalSuspension(file: file)
        try suspension.suspend(.session("a"), [claude.identity])
        #expect(try await eventually { isStopped(claude.process) })
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        suspension.resume(.session("a"))
        #expect(try await eventually { !isStopped(claude.process) })
        #expect(FileManager.default.fileExists(atPath: file.path))
        SignalSuspension(file: file).releaseLeftovers()
        try await Task.sleep(for: .milliseconds(200))
        #expect(claude.process.isRunning)
    }

    @Test(arguments: [false, true])
    func unreadableRecordsKeepNoProcessStopped(entirely: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let codex = try child(), other = try child()
        defer { [codex, other].forEach { kill($0.process.processIdentifier, SIGKILL) } }
        let crashed = SignalSuspension(file: file)
        try crashed.suspend(.session("a"), [other.identity])
        let readable = try String(contentsOf: file, encoding: .utf8)
        try crashed.suspend(.codex, [codex.identity])
        #expect(try await eventually { isStopped(codex.process) && isStopped(other.process) })
        let text = entirely ? "{" : #"[{"group":{"later":{}},"processes":[{"pid":"x"}]},"# + readable.dropFirst()
        try text.write(to: file, atomically: true, encoding: .utf8)
        let identity = codex.identity
        SignalSuspension(file: file, sharedProcesses: { [identity] }).releaseLeftovers()
        #expect(try await eventually { !isStopped(codex.process) && (entirely || !other.process.isRunning) })
        #expect(codex.process.isRunning)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func reusedPIDGetsNoSignal() async throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let other = try child()
        defer { kill(other.process.processIdentifier, SIGKILL) }
        let earlier = ProcessIdentity(pid: other.identity.pid, start: ProcessStart(seconds: 1, microseconds: 0))
        let suspension = SignalSuspension(file: file)
        try suspension.suspend(.session("a"), [earlier])
        suspension.terminate(.session("a"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(other.process.isRunning && !isStopped(other.process))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func unrecordedGroupKeepsRunning() throws {
        let process = try child()
        defer { kill(process.process.processIdentifier, SIGKILL) }
        let suspension = SignalSuspension(file: URL(filePath: "/dev/null/suspended.json"))
        #expect(throws: (any Error).self) { try suspension.suspend(.codex, [process.identity]) }
        #expect(!suspension.isSuspended(.codex) && !isStopped(process.process))
    }
}
