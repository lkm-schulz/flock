import AgentKit
import Foundation

/// Sessions paused by system sleep.
struct SleepPause {
    struct Session {
        /// From here the age of the prompt cache counts; nil when unknown.
        let cacheUse: ContinuousClock.Instant?
        let idleSince: Date?
        var cachedUntil: Date?
        /// Why the session couldn't be stopped.
        var problem: String?
    }

    var sessions: [String: Session] = [:]
    /// Start of the present sleep; nil once the Mac is fully awake.
    var asleepSince: ContinuousClock.Instant?
    var slept: Duration = .zero
    /// At least one prompt cache may have expired, so the user chooses which sessions continue.
    var awaitsDecision = false
}

/// The agent process of the session is suspended and would leave a request unanswered.
struct SessionPausedError: LocalizedError {
    let provider: Provider
    var errorDescription: String? {
        provider == .codex ? "Codex is paused. Choose which paused sessions to resume first."
            : "This session is paused. Choose whether to resume it first."
    }
}

// MARK: Sleep and Wake

extension SessionEngine {
    package nonisolated func follow(_ power: any SystemPower,
                                    lifetime: @escaping @Sendable () -> PromptCacheLifetime = { .current() }) {
        power.onWillSleep { [weak self, weak power] in
            guard let self, let power else { return }
            // An agent that doesn't confirm the cancellation must not keep the others from being paused.
            await wait(atMost: .seconds(10)) { await self.cancelIdleCompactions() }
            await pauseWorkingSessions(power: power)
        }
        power.onFullWake { [weak self] in await self?.wake(lifetime: lifetime()) }
    }

    /// Suspends the agents of all working sessions, unless the Mac is fully awake again by then.
    private func pauseWorkingSessions(power: any SystemPower) async {
        let start = ContinuousClock.now
        holdsCodexStarts = true
        defer { holdsCodexStarts = false }
        // Sessions of an open decision stay as they are.
        let working = sessions.filter { id, session in session.isWorking && !(pause.sessions[id] != nil && isSuspended(id)) }
        let agents = await withTaskGroup(of: (String, Result<AgentProcesses, any Error>).self) { group in
            for (id, session) in working {
                guard let runtime = session.connection?.runtime else { continue }
                group.addTask {
                    do { return (id, .success(try await Self.whileResponsive { try await runtime.agentProcesses })) }
                    catch { return (id, .failure(error)) }
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        if agents.values.contains(where: { (try? $0.get())?.shared == true }) {
            // The handshake of a new session with a suspended daemon would fail.
            let startups = sessions.filter { $0.value.chat.status == "connecting" && provider(of: $0.key) == .codex }
                .compactMap(\.value.connection?.startup)
            await wait(atMost: .seconds(3)) { for startup in startups { await startup.value } }
        }

        guard !power.isFullyAwake else { return }
        for (id, agent) in agents {
            guard let session = sessions[id], session.isWorking else { continue }
            do {
                let group = try agent.get()
                if group.shared, !peerDirectories().isEmpty {
                    throw RuntimeError("Another Flock installation shares the Codex service.")
                }
                try suspension.suspend(group.shared ? .codex : .session(id), group.processes)
            } catch {
                Self.log("couldn't pause \(id): \(error.localizedDescription)")
                unpaused[id] = error.localizedDescription
                continue
            }
            let cacheUse = session.lastCacheUse
            pause.sessions[id] = SleepPause.Session(cacheUse: cacheUse, idleSince: cacheUse.map {
                Date(timeIntervalSinceNow: -TimeInterval((start - $0).components.seconds))
            })
        }
        if !pause.sessions.isEmpty { pause.asleepSince = pause.asleepSince ?? start }
    }

    /// Resumes the paused sessions when all prompt caches are likely valid, else leaves the choice to the user. An open
    /// choice stays open.
    func wake(lifetime: PromptCacheLifetime, now: ContinuousClock.Instant = .now) {
        reportUnpausedSessions()
        guard let start = pause.asleepSince else { return }
        pause.asleepSince = nil
        pause.slept += now - start
        for (id, session) in pause.sessions {
            guard let provider = provider(of: id) else { continue }
            let limit = lifetime.duration(for: provider)
            if session.cachedUntil == nil {
                pause.sessions[id]?.cachedUntil = session.idleSince.map { $0 + TimeInterval(limit.components.seconds) } ?? .distantPast
            }
            if session.cacheUse.map({ now - $0 > limit }) ?? true { pause.awaitsDecision = true }
        }
        guard !pause.awaitsDecision else { return }
        for id in Array(pause.sessions.keys) { unpause(id) }
    }

    private func reportUnpausedSessions() {
        for (id, reason) in unpaused where sessions[id] != nil {
            let notice = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: .notice(.init(
                kind: .warning, text: "Couldn’t pause this session during sleep: \(reason)"
            )))
            applyAgentEvent(.conversation(.upsert([notice])), for: id)
        }
        unpaused = [:]
    }

    /// A runtime can wait for a suspended agent that doesn't read its input.
    private static func whileResponsive<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await within(.seconds(2), orThrow: "The agent doesn’t accept requests", work)
    }

    private static func log(_ message: String) { FileHandle.standardError.write(Data("flockd: \(message)\n".utf8)) }
}

// MARK: Decision

extension SessionEngine {
    /// Continues the sessions `resumed` and interrupts the sessions `stopped`, which together are all paused sessions.
    /// A session that couldn't be stopped stays in the pause with the reason. Its agent stays suspended when the
    /// interrupt couldn't be written, and with a Codex session all other Codex sessions, because they share one process.
    func endPause(resuming resumed: Set<String>, stopping stopped: Set<String>) async throws {
        guard pause.awaitsDecision, pause.asleepSince == nil, !endingPause else { throw RuntimeError("No sessions wait to be resumed") }
        // The Codex sessions share one process, so a choice for some of them can't take effect.
        guard Set(pause.sessions.keys).isSubset(of: resumed.union(stopped)) else {
            throw RuntimeError("More sessions were paused. Check the list again.")
        }
        endingPause = true
        defer { endingPause = false }
        let stopping = stopped.subtracting(resumed).intersection(pause.sessions.keys)
        // The interrupts must be waiting when the agents continue, or the agents would send their next request first.
        let replies = await postInterrupts(stopping)
        guard pause.asleepSince == nil else { throw RuntimeError("Your Mac went to sleep. Choose again.") }
        var held = stopping.filter { replies[$0] == nil }
        if suspension.isSuspended(.codex), held.contains(where: { provider(of: $0) == .codex }) {
            for id in pause.sessions.keys where provider(of: id) == .codex && held.insert(id).inserted && stopping.contains(id) {
                // The interrupt waits in the socket and ends the turn once Codex continues, whatever the user chooses next.
                pause.sessions[id]?.problem = "Another Codex session couldn’t be stopped"
            }
        }
        let interrupted = stopping.subtracting(held)
        for id in resumed.subtracting(held) { unpause(id) }
        for id in interrupted { suspension.resume(.session(id)) }
        resumeCodexIfUnused(except: interrupted)
        await withTaskGroup(of: Void.self) { group in
            for id in interrupted {
                guard let reply = replies[id] else { continue }
                group.addTask { await self.confirmStop(id, reply: reply) }
            }
        }
    }

    private typealias Reply = @Sendable () async throws -> Void

    /// Replies of the written interrupts. A session without a reply keeps its problem.
    private func postInterrupts(_ ids: Set<String>) async -> [String: Reply] {
        var replies: [String: Reply] = [:]
        await withTaskGroup(of: (String, Result<Reply, any Error>).self) { group in
            for id in ids {
                guard let runtime = sessions[id]?.connection?.runtime else { continue }
                pause.sessions[id]?.problem = nil
                sessions[id]?.endsSeen = true
                group.addTask {
                    do { return (id, .success(try await Self.whileResponsive { try await runtime.postInterrupt() })) }
                    catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                switch result {
                case .success(let reply): replies[id] = reply
                case .failure(let error): failStop(id, error.localizedDescription)
                }
            }
        }
        return replies
    }

    private func failStop(_ id: String, _ problem: String) {
        guard pause.sessions[id] != nil else { return }
        sessions[id]?.endsSeen = false
        pause.sessions[id]?.problem = problem
    }

    private func confirmStop(_ id: String, reply: Reply) async {
        do { try await reply() } catch { return failStop(id, error.localizedDescription) }
        // Codex confirms the interrupt before it reports the end of the turn.
        let deadline = ContinuousClock.now + .seconds(5)
        while pause.sessions[id] != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        failStop(id, "The agent didn’t end the turn")
    }

    /// The session needs no decision any more.
    private func unpause(_ id: String) {
        guard pause.sessions.removeValue(forKey: id) != nil else { return }
        suspension.resume(.session(id))
        resumeCodexIfUnused(except: [])
        if pause.sessions.isEmpty { pause = SleepPause() }
    }

    private func resumeCodexIfUnused(except stopping: Set<String>) {
        guard !pause.sessions.keys.contains(where: { provider(of: $0) == .codex && !stopping.contains($0) }) else { return }
        suspension.resume(.codex)
    }

    /// Events sent before the suspension can still arrive, for example the end of the turn.
    func endPauseOnceIdle(_ id: String) {
        guard pause.sessions[id] != nil, sessions[id]?.isWorking != true else { return }
        unpause(id)
    }

    /// Takes a closed session out of the pause and ends its suspended agent. Codex work ends with an interrupt, because
    /// the shared daemon continues. Returns whether `runtime` was stopped or stops with the interrupt.
    func endPause(ofClosed id: String, runtime: any AgentRuntime) async -> Bool {
        let interrupts = pause.sessions[id] != nil && provider(of: id) == .codex && suspension.isSuspended(.codex)
        let reply: Reply? = interrupts ? try? await Self.whileResponsive { try await runtime.postInterrupt() } : nil
        suspension.terminate(.session(id))
        unpause(id)
        guard interrupts else { return false }
        let key = UUID()
        let end = Task {
            // The daemon drops an interrupt whose connection closed while the daemon was suspended.
            try? await awaitRunning(.codex)
            await confirmInterrupt(reply, of: runtime)
            await runtime.stop()
            closedCodexSessions[key] = nil
        }
        closedCodexSessions[key] = end
        if !suspension.isSuspended(.codex) { await end.value }
        return true
    }

    /// Interrupts the paused turns before the service ends: a suspended agent would never continue, and a resumed one
    /// would send its context again. The turns stay `running`, so the next start offers to continue them.
    ///
    /// The daemon continues in any case, because other apps use it as well. A turn whose interrupt couldn't be written
    /// gets another one right after.
    func stopPausedAgents() async {
        let codex = pause.sessions.keys.filter { provider(of: $0) == .codex }.compactMap { id in
            let connection = sessions[id]?.connection
            // Detached first: the end of the turn must not reach the catalog.
            sessions[id]?.connection = nil
            connection?.events.finish()
            return connection?.runtime
        }
        let replies = await withTaskGroup(of: (Int, Reply?).self) { group in
            for (index, runtime) in codex.enumerated() {
                group.addTask { (index, try? await Self.whileResponsive { try await runtime.postInterrupt() }) }
            }
            return await group.reduce(into: [Int: Reply]()) { $0[$1.0] = $1.1 }
        }
        suspension.resume(.codex)
        await withTaskGroup(of: Void.self) { group in
            for (index, runtime) in codex.enumerated() {
                let reply = replies[index]
                group.addTask { await self.confirmInterrupt(reply, of: runtime) }
            }
        }
        for runtime in codex { await runtime.stop() }
        for end in closedCodexSessions.values { await end.value }
        pause = SleepPause()
    }

    /// Waits a limited time for the interrupt of an agent that runs again, and repeats an interrupt without `reply`.
    private func confirmInterrupt(_ reply: Reply?, of runtime: any AgentRuntime) async {
        await wait(atMost: .seconds(3)) {
            do {
                if let reply { try await reply() } else { try await runtime.postInterrupt()() }
            } catch { Self.log("couldn't interrupt a paused turn: \(error.localizedDescription)") }
        }
    }
}

// MARK: State

extension SessionEngine {
    func provider(of id: String) -> Provider? { state.session(id)?.provider.flatMap(Provider.init) }

    func isSuspended(_ id: String) -> Bool {
        suspension.isSuspended(.session(id)) || (provider(of: id) == .codex && suspension.isSuspended(.codex))
    }

    /// Throws for an account change that needs the suspended process.
    func requireRunning(_ provider: Provider) throws {
        if provider == .codex, suspension.isSuspended(.codex) { throw SessionPausedError(provider: provider) }
    }

    /// Returns once the shared process of the agent can answer.
    func awaitRunning(_ provider: Provider) async throws {
        while provider == .codex, holdsCodexStarts || suspension.isSuspended(.codex) {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// `catalog` with the pause, which the saved catalog leaves out.
    func reportingPause(_ catalog: Catalog) -> Catalog {
        guard !pause.sessions.isEmpty else { return catalog }
        var catalog = catalog
        for (id, session) in pause.sessions {
            try? catalog.update(id) {
                $0.pause = .init(idleSince: session.idleSince, cachedUntil: session.cachedUntil, problem: session.problem,
                                 isRunning: !isSuspended(id))
            }
        }
        if pause.awaitsDecision { catalog.sleptBeforeDecision = TimeInterval(pause.slept.components.seconds) }
        return catalog
    }
}

extension RuntimeSession {
    /// The agent works on a turn or with subagents, so that it sends requests without the user. An idle compaction and
    /// a turn that waits for the user don't count.
    var isWorking: Bool {
        switch chat.status {
        case "working": idleTurn?.isRunning != true
        case "idle", "done":
            // The history also lists subagents that ended with an earlier process, without a recorded end.
            chat.conversation?.subagents.contains {
                !$0.isFinished && $0.started.map { $0 > connection?.opened ?? .distantFuture } == true
            } == true
        default: false
        }
    }
}
