import AgentKit
import FileStoreKit
@testable import FlockKit
import Foundation
import Testing

@Suite struct SessionFactsTests {
    private let early = Date(timeIntervalSince1970: 100)
    private let late = Date(timeIntervalSince1970: 200)

    private func session(_ provider: Provider, id: String = "Flock/a", sessionID: String? = nil, model: String? = nil) -> Catalog.Session {
        .init(id: id, name: "Chat", directory: nil, provider: provider.rawValue, sessionID: sessionID, terminalID: "", status: "done", modelName: model)
    }

    @Test func unknownFactsStayNil() {
        #expect(SessionFacts(session(.antigravity), stats: nil, saved: nil, reported: nil) == SessionFacts())
    }

    @Test func reportedWindowCountsOnlyForModelOfLastRequest() {
        let saved = SavedSession(bytes: 1, context: .init(tokens: 50, model: "claude-opus-5-6", date: late))
        func window(_ model: String) -> Int? {
            SessionFacts(session(.claude), stats: nil, saved: .success(saved), reported: .init(tokens: 10, window: 100, model: model)).contextWindow
        }
        #expect(window("claude-opus-5-6[1m]") == 100)
        #expect(window("claude-sonnet-5-6") == nil)
    }

    @Test func newerFileWinsOverCatalogIndexAndReportedContext() {
        let reported = ReportedContext(tokens: 90, window: 100, model: "m")
        let stats = MessageStats(first: early, last: early, count: 3, prompts: 1)
        let compacted = SavedSession(started: early, updated: late, bytes: 7, model: "New", context: .init())
        let facts = SessionFacts(session(.claude, model: "Old"), stats: stats, saved: .success(compacted), reported: reported)
        #expect(facts == SessionFacts(started: early, lastActive: late, messages: 3, prompts: 1, bytes: 7, model: "New"))
        #expect(SessionFacts(session(.antigravity), stats: nil, saved: .success(.init(bytes: 7)), reported: reported).contextTokens == 90)
    }

    @Test func startIsNeverTakenFromTheFirstIndexedMessage() {
        let stats = MessageStats(first: early, last: late, count: 1, prompts: 1)
        #expect(SessionFacts(session(.claude), stats: stats, saved: nil, reported: nil).started == nil)
    }

    @Test func copiesCacheExpiry() {
        let saved = SavedSession(bytes: 1, context: .init(tokens: 50, model: "m", cacheExpiry: late))
        #expect(SessionFacts(session(.claude), stats: nil, saved: .success(saved), reported: nil).cacheExpiry == late)
    }

    @Test func failedFileLeavesContextUnknownAndStatesTheReason() {
        let reported = ReportedContext(tokens: 90, window: 100, model: "m")
        let stats = MessageStats(count: 1, prompts: 1)
        func facts(_ error: SavedSessionError, stats: MessageStats?, sent: Bool? = nil, status: String = "done") -> SessionFacts {
            var session = session(.claude)
            session.hasSent = sent
            session.status = status
            return SessionFacts(session, stats: stats, saved: .failure(error), reported: reported)
        }
        let failed = facts(.missing, stats: stats)
        #expect(failed.contextTokens == nil && failed.contextWindow == nil)
        #expect(failed.issue == "session file not found")
        // Agents write the file with the first prompt.
        #expect(facts(.missing, stats: nil, sent: false).issue == nil)
        #expect(facts(.missing, stats: nil, sent: true, status: "working").issue == nil)

        let report = SessionFactsReport(facts: ["a": failed, "b": failed, "c": SessionFacts()], indexError: nil)
        #expect(report.issue == "Couldn’t load all details of 2 sessions: session file not found")
        #expect(SessionFactsReport(facts: ["a": SessionFacts()], indexError: nil).issue == nil)
        #expect(SessionFactsReport(facts: [:], indexError: SavedSessionError.missing).issue?.contains("message counts") == true)
    }

    @Test func reportsKeepWindowOnlyForSameModel() async throws {
        let index = MessageIndex(url: nil)
        await index.record(.init(tokens: 10, window: 100, model: "a"), session: "s")
        await index.record(.init(tokens: 20, window: nil, model: "a"), session: "s")
        #expect(try await index.contexts()["s"] == .init(tokens: 20, window: 100, model: "a"))
        await index.record(.init(tokens: 30, window: nil, model: "b"), session: "s")
        #expect(try await index.contexts()["s"] == .init(tokens: 30, window: nil, model: "b"))
        // Unknown tokens replace the count of the earlier report.
        await index.record(.init(tokens: nil, window: 300, model: "b"), session: "s")
        #expect(try await index.contexts()["s"] == .init(tokens: nil, window: 300, model: "b"))
        #expect(ReportedContext(SessionStatus()) == nil)
    }

    @Test func readsSessionFilesOfEveryAgent() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let claudeID = UUID().uuidString.lowercased(), agyID = UUID().uuidString.lowercased()
        let project = home.appending(path: "claude/projects/-tmp"), conversations = home.appending(path: "gemini/antigravity-cli/conversations")
        let codex = home.appending(path: "codex")
        for folder in [project, conversations, codex] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data((#"{"type":"assistant","message":{"model":"claude-opus-5-6","usage":{"input_tokens":70,"output_tokens":7}}}"# + "\n").utf8)
            .write(to: project.appending(path: claudeID + ".jsonl"))
        try Data("1234".utf8).write(to: conversations.appending(path: agyID + ".db"))
        let rollout = codex.appending(path: "rollout.jsonl")
        try Data(([
            #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Old"}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Fix it"}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Looking"}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Fixed"}]}}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":30},"model_context_window":120}}}"#,
        ].joined(separator: "\n") + "\n").utf8).write(to: rollout)
        // Codex leaves the database of an older schema behind.
        try Data().write(to: codex.appending(path: "state_5.sqlite"))
        let database = try SQLiteConnection(codex.appending(path: "state_10.sqlite"), subject: "Test")
        try database.run("CREATE TABLE threads (id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, model TEXT)")
        try database.run("INSERT INTO threads VALUES('thread', ?, 100, 200, 'gpt-6.3-astra')", [rollout.path])

        let files = SavedSessions(
            claude: ClaudeRuntime(binary: "", environment: ["CLAUDE_CONFIG_DIR": home.appending(path: "claude").path]),
            codexHome: codex, geminiHome: home.appending(path: "gemini")
        )
        let codexSession = session(.codex, id: "codex", sessionID: "thread")
        let results = await files.read([
            session(.claude, id: "claude", sessionID: claudeID), codexSession, session(.antigravity, id: "agy", sessionID: agyID),
            session(.codex, id: "missing", sessionID: "other"), session(.codex, id: "new"),
        ])
        let saved = results.compactMapValues { try? $0.get() }
        #expect(saved["claude"]?.context == .init(tokens: 77, model: "claude-opus-5-6"))
        #expect(saved["claude"]?.model == "Opus 5.6")
        #expect(saved["codex"]?.context == .init(tokens: 30, window: 120))
        #expect(saved["codex"]?.model == "GPT-6.3 Astra")
        #expect(saved["codex"]?.started == early && saved["codex"]?.updated == late)
        #expect(saved["agy"] == SavedSession(bytes: 4))
        #expect(throws: SavedSessionError.missing) { try results["missing"]?.get() }
        #expect(results["new"] == nil)
        #expect(try await files.lastExchange(codexSession) == SavedExchange(request: "Fix it", reply: "Fixed"))

        // The count before a compaction no longer applies.
        let compacted = try Data(contentsOf: rollout) + Data(#"{"type":"compacted","payload":{}}"#.utf8) + Data("\n".utf8)
        try compacted.write(to: rollout)
        #expect(try await files.read([codexSession])["codex"]?.get().context == .init())

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: rollout.path)
        let unreadable = await files.read([codexSession])["codex"]
        #expect(throws: CocoaError.self) { try unreadable?.get() }
        await #expect(throws: CocoaError.self) { try await files.lastExchange(codexSession) }

        try database.run("DROP TABLE threads")
        let failed = await files.read([codexSession])["codex"]
        #expect(throws: SQLiteError.self) { try failed?.get() }
    }
}
