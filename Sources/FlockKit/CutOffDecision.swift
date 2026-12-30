import AgentKit
import Foundation
import Observation

/// Decision of the user about the sessions of `PausedSessions` or `InterruptedSessions`: which ones to resume, the
/// progress, and why a session failed.
///
/// Contract:
/// - Lives as long as the app, not as long as the dialog. Everything about a session stays until the catalog shows that
///   the session is no longer paused or interrupted.
/// - At most one request runs at a time. A request keeps running while the dialog is closed.
/// - A session dismissed meanwhile is never continued.
@MainActor @Observable
package final class CutOffDecision {
    package enum Cause { case sleep, serviceStop }
    package enum Progress { case resuming, ending }
    package typealias Entry = (workspace: Catalog.Workspace, session: Catalog.Session)
    /// Runs a command and passes the resulting catalog to `update` before returning.
    package typealias Perform = @MainActor (FlockCommand) async throws -> Void
    /// Asks for a sign-in and runs the step after a successful one.
    package typealias SignIn = @MainActor (AgentKind, _ then: @escaping @MainActor () -> Void) -> Void

    /// Sessions that wait for the decision, in sidebar order.
    package private(set) var entries: [Entry] = []
    package var choices = ResumeChoices()
    package private(set) var statuses: [String: SessionStatus] = [:]
    /// Reason of a failure by session ID.
    package private(set) var issues: [String: String] = [:]
    /// Reason why the whole request failed.
    package private(set) var issue: String?
    package private(set) var progress: Progress?
    /// Session in progress.
    package private(set) var pending: String?

    private let cause: Cause
    @ObservationIgnored private let lifetime: () -> PromptCacheLifetime
    /// Sessions without a decision, also the ones that are not in `entries` because they reconnect.
    @ObservationIgnored private var undecided: [String: Catalog.Session] = [:]
    @ObservationIgnored private var slept: TimeInterval = 0

    package init(cause: Cause, lifetime: @escaping () -> PromptCacheLifetime = { .current() }) {
        (self.cause, self.lifetime) = (cause, lifetime)
    }

    package func update(_ catalog: Catalog) {
        let sessions: [Catalog.Session]
        switch cause {
        case .sleep:
            entries = catalog.pausedSessions
            sessions = catalog.openWorkspaces.flatMap(\.openSessions).filter { $0.pause != nil }
            slept = catalog.sleptBeforeDecision ?? 0
        case .serviceStop:
            entries = catalog.interruptedSessions
            sessions = catalog.undecidedTurns
        }
        undecided = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        statuses = statuses.filter { isKept($0.key) }
        switch cause {
        case .sleep:
            issues = undecided.compactMapValues { $0.pause?.problem.map { "Couldn’t stop session: \($0)" } }
            if undecided.isEmpty, progress == nil { issue = nil }
        case .serviceStop: issues = issues.filter { isKept($0.key) }
        }
        updateChoices()
    }

    /// Takes the reply to `cutOffStatuses`, which leaves out sessions that reconnect.
    package func receive(_ latest: [String: SessionStatus]) {
        let next = statuses.merging(latest.filter { isKept($0.key) }) { $1 }
        guard next != statuses else { return }
        statuses = next
        updateChoices()
    }

    /// End of the prompt cache, an estimate; nil while unknown. The service knows the end for a paused session. An
    /// interrupted one counts from its latest activity.
    package func cachedUntil(_ session: Catalog.Session) -> Date? {
        if let pause = session.pause { return pause.cachedUntil }
        guard let provider = session.provider.flatMap(Provider.init(rawValue:)) else { return nil }
        return statuses[session.id]?.idleSince.map { $0 + TimeInterval(lifetime().minutes(for: provider) * 60) }
    }

    /// Resumes the sessions `resumed` and ends all others in `entries`. Returns nil while another request runs.
    @discardableResult
    package func decide(resuming resumed: [String], perform: @escaping Perform,
                        signIn: @escaping SignIn = { _, _ in }) -> Task<Void, Never>? {
        let ended = entries.map(\.session.id).filter { !resumed.contains($0) }
        return run(resumed.isEmpty ? .ending : .resuming) { [self] in
            switch cause {
            case .sleep:
                do { try await perform(.endPause(resume: resumed, stop: ended)) }
                catch { issue = "Couldn’t end the pause: \(error.localizedDescription)" }
            case .serviceStop:
                await dismiss(ended, perform: perform)
                await resume(resumed, perform: perform, signIn: signIn)
            }
        }
    }

    private func run(_ progress: Progress, _ request: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard self.progress == nil else { return nil }
        self.progress = progress
        issue = nil
        return Task {
            await request()
            self.progress = nil
        }
    }

    private func resume(_ ids: [String], perform: @escaping Perform, signIn: @escaping SignIn) async {
        defer { pending = nil }
        var refused: [String] = [], required: SignInRequired?
        for id in ids {
            // Dismissed, closed, or continued in the chat meanwhile.
            guard let session = undecided[id] else { continue }
            // One window for all sessions of the agent.
            if let required, session.provider.flatMap(Provider.init(rawValue:))?.kind == required.kind {
                issues[id] = Self.continueIssue(required)
                refused.append(id)
                continue
            }
            pending = id
            issues[id] = nil
            do { try await perform(.continueInterrupted(id)) }
            catch {
                issues[id] = Self.continueIssue(error)
                if let error = error as? SignInRequired {
                    required = required ?? error
                    refused.append(id)
                }
            }
        }
        guard let required else { return }
        signIn(required.kind) { [self] in
            _ = run(.resuming) { await self.resume(refused, perform: perform, signIn: signIn) }
        }
    }

    private static func continueIssue(_ error: any Error) -> String { "Couldn’t continue session: \(error.localizedDescription)" }

    private func dismiss(_ ids: [String], perform: Perform) async {
        guard !ids.isEmpty else { return }
        for id in ids { issues[id] = nil }
        do { try await perform(.dismissInterrupted(ids)) }
        catch {
            for id in ids { issues[id] = "Couldn’t dismiss session: \(error.localizedDescription)" }
        }
    }

    /// The session in progress counts as running until the agent refuses the prompt.
    private func isKept(_ id: String) -> Bool { undecided[id] != nil || pending == id }

    private func updateChoices() {
        var next = choices
        next.update(entries.map { ($0.session.id, cachedUntil($0.session)) },
                    undecided: Set(undecided.keys).union(pending.map { [$0] } ?? []), slept: slept)
        if next != choices { choices = next }
    }
}
