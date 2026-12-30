import AgentKit
import AntigravityKit
import ClaudeKit
import CodexKit
import Foundation

/// Context an agent reported while the session ran in Flock.
struct ReportedContext: Sendable, Equatable {
    var tokens: Int?
    var window: Int?
    /// ID of the model the values belong to.
    var model: String?

    init(tokens: Int?, window: Int?, model: String?) {
        self.tokens = tokens
        self.window = window
        self.model = model
    }

    /// Nil when `status` has neither token count nor window.
    init?(_ status: SessionStatus) {
        let tokens = status.contextTokens.flatMap { $0 > 0 ? $0 : nil }
        guard tokens != nil || status.contextWindowSize != nil else { return nil }
        self.init(tokens: tokens, window: status.contextWindowSize, model: status.contextModel ?? status.setting(.model)?.current)
    }

    /// Whether the values belong to `model`. Transcripts leave out the context suffix of the model ID.
    func belongs(to model: String?) -> Bool {
        self.model.map(ClaudeSettings.baseModel) == model.map(ClaudeSettings.baseModel)
    }

    /// Keeps the window of `earlier` when this report has none for the same model.
    func keepingWindow(of earlier: ReportedContext?) -> ReportedContext {
        guard window == nil, let earlier, earlier.window != nil, earlier.belongs(to: model) else { return self }
        return ReportedContext(tokens: tokens, window: earlier.window, model: earlier.model)
    }
}

/// Facts of one session for the session browser. Nil means unknown, never zero.
package struct SessionFacts: Codable, Sendable, Equatable {
    package var started: Date?
    package var lastActive: Date?
    /// Indexed prompts, replies, and plans.
    package var messages: Int?
    /// Messages the user wrote.
    package var prompts: Int?
    /// Size of the session file of the agent.
    package var bytes: Int64?
    /// Display name.
    package var model: String?
    /// Tokens in the last context.
    package var contextTokens: Int?
    package var contextWindow: Int?
    package var cacheExpiry: Date?
    /// Why part of the facts is missing.
    package var issue: String?

    package init(started: Date? = nil, lastActive: Date? = nil, messages: Int? = nil, prompts: Int? = nil,
                 bytes: Int64? = nil, model: String? = nil, contextTokens: Int? = nil, contextWindow: Int? = nil,
                 cacheExpiry: Date? = nil, issue: String? = nil) {
        self.started = started
        self.lastActive = lastActive
        self.messages = messages
        self.prompts = prompts
        self.bytes = bytes
        self.model = model
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
        self.cacheExpiry = cacheExpiry
        self.issue = issue
    }

    /// The agent writes every request to its file, also those outside Flock, so the file wins over the catalog and the
    /// reported context. `saved` is nil when no file was looked up. `indexIssue` is why the message counts are missing.
    init(_ session: Catalog.Session, stats: MessageStats?, saved: Result<SavedSession, any Error>?, reported: ReportedContext?,
         indexIssue: (any Error)? = nil) {
        let file = try? saved?.get()
        started = session.startedAt ?? file?.started
        lastActive = [stats?.last, file?.updated, file?.context?.date].compactMap(\.self).max()
        messages = stats?.count
        prompts = stats?.prompts
        bytes = file?.bytes
        model = file?.model ?? session.modelName
        if let context = file?.context {
            contextTokens = context.tokens
            contextWindow = context.window
            cacheExpiry = context.cacheExpiry
            // The reported window counts only for the model of the last request.
            if contextWindow == nil, let model = context.model, let reported, reported.belongs(to: model) {
                contextWindow = reported.window
            }
        } else if file != nil || saved == nil {
            contextTokens = reported?.tokens
            contextWindow = reported?.window
        }
        issue = (Self.failure(saved, of: session, hasMessages: stats != nil) ?? indexIssue)?.localizedDescription
    }

    private static func failure(_ saved: Result<SavedSession, any Error>?, of session: Catalog.Session, hasMessages: Bool) -> (any Error)? {
        guard case .failure(let error) = saved else { return nil }
        // Agents write the file with the first prompt.
        if error as? SavedSessionError == .missing, session.isWorking || (session.hasSent == false && !hasMessages) { return nil }
        return error
    }
}

package struct SessionFactsReport: Codable, Sendable {
    package var facts: [String: SessionFacts]
    /// Why part of the facts is missing.
    package var issue: String?

    package init(facts: [String: SessionFacts] = [:], issue: String? = nil) {
        self.facts = facts
        self.issue = issue
    }

    /// `indexError` is why the counts of every session are missing. Reasons of single sessions are summed up.
    init(facts: [String: SessionFacts], indexError: (any Error)?) {
        var issues = [String]()
        if let indexError { issues.append("Couldn’t load message counts: \(indexError.localizedDescription)") }
        let reasons = facts.values.compactMap(\.issue)
        if !reasons.isEmpty {
            let sessions = facts.count == 1 ? "" : reasons.count == 1 ? " of 1 session" : " of \(reasons.count) sessions"
            issues.append("Couldn’t load all details\(sessions)"
                + (Set(reasons).count == 1 ? ": \(reasons[0])" : ". Preview a session to see the reason."))
        }
        self.init(facts: facts, issue: issues.isEmpty ? nil : issues.joined(separator: "\n"))
    }
}

/// Session files of every agent.
struct SavedSessions: Sendable {
    private let sources: [Provider: any SavedSessionSource]

    init(claude: ClaudeRuntime = ClaudeRuntime(), codexHome: URL = CodexHome.defaultURL, geminiHome: URL = GeminiHome.defaultURL) {
        sources = [
            .claude: ClaudeSavedSessions { claude.transcriptFile($0) },
            .codex: CodexSavedSessions(home: codexHome),
            .antigravity: AntigravitySavedSessions(home: geminiHome),
        ]
    }

    /// Results by catalog ID; sessions without an agent session ID are absent.
    func read(_ sessions: [Catalog.Session]) async -> [String: Result<SavedSession, any Error>] {
        await Task.detached(priority: .userInitiated) {
            var result = [String: Result<SavedSession, any Error>]()
            for (provider, sessions) in Dictionary(grouping: sessions, by: { $0.provider.flatMap(Provider.init) }) {
                guard let source = provider.flatMap({ sources[$0] }) else { continue }
                let saved = source.read(Set(sessions.compactMap(\.sessionID)))
                for session in sessions { result[session.id] = session.sessionID.flatMap { saved[$0] } }
            }
            return result
        }.value
    }

    /// Follows `SavedSessionSource.lastExchange`.
    func lastExchange(_ session: Catalog.Session) async throws -> SavedExchange? {
        guard let id = session.sessionID, let source = session.provider.flatMap(Provider.init).flatMap({ sources[$0] }) else { return nil }
        return try await Task.detached(priority: .userInitiated) { try source.lastExchange(id) }.value
    }
}
