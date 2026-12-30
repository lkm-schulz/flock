import CryptoKit
import AgentKit
import CodexKit
import FileStoreKit
import Foundation
import ShellKit
import SQLite3

private struct MessageQuery {
    var needle = ""
    var workspace: String?
    var agent: String?
    var user: Bool?
    var archived: Bool?
    var after: Date?

    init(_ raw: String) {
        var words = [String]()
        for match in raw.matches(of: /[^\s:"]+:"[^"]*"|"[^"]*"|[^\s]+/) {
            let word = String(match.output)
            if word.count >= 2, word.first == "\"", word.last == "\"" {
                words.append(String(word.dropFirst().dropLast()))
                continue
            }
            let parts = word.lowercased().split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                switch parts[0] {
                case "workspace": workspace = value
                case "agent": agent = value
                case "from" where ["me", "assistant"].contains(value): user = value == "me"
                case "is" where ["archived", "current"].contains(value): archived = value == "archived"
                case "after":
                    after = try? Date(value, strategy: .iso8601.year().month().day())
                    if after == nil { words.append(word) }
                default: words.append(word)
                }
            } else {
                words.append(word.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
            }
        }
        needle = words.joined(separator: " ")
    }
}

private func openIndex(_ url: URL?) throws -> SQLiteConnection {
    if let url {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let db = try SQLiteConnection(url, subject: "Search index")
    // FTS5 needs three scalars. SQLite lower() only handles ASCII.
    guard sqlite3_create_function_v2(db.handle, "contains_literal", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, args in
        guard let args, let body = sqlite3_value_text(args[0]), let query = sqlite3_value_text(args[1]) else {
            sqlite3_result_int(context, 0)
            return
        }
        let match = String(cString: body).range(of: String(cString: query), options: [.caseInsensitive, .literal])
        sqlite3_result_int(context, match == nil ? 0 : 1)
    }, nil, nil, nil) == SQLITE_OK else { throw db.error }
    try db.run("""
        CREATE TABLE IF NOT EXISTS messages (
            session TEXT, item TEXT, role TEXT, stamp REAL, body TEXT, UNIQUE(session, item)
        )
        """)
    try db.run("CREATE TABLE IF NOT EXISTS read_marks (session TEXT PRIMARY KEY, latest TEXT, previous TEXT)")
    try db.run("CREATE TABLE IF NOT EXISTS summaries (session TEXT, source TEXT, body TEXT, UNIQUE(session,source))")
    try db.run("CREATE TABLE IF NOT EXISTS contexts (session TEXT PRIMARY KEY, tokens INTEGER, size INTEGER, model TEXT)")
    // Final outcome of reading the provider files of a session (`MessageIndex.ImportOutcome`) and the version of the reader.
    try db.run("CREATE TABLE IF NOT EXISTS imports (session TEXT PRIMARY KEY, outcome TEXT, reader INTEGER)")
    try db.run("CREATE VIRTUAL TABLE IF NOT EXISTS terms USING fts5(body, content='messages', tokenize='trigram')")
    try db.run("""
        CREATE TRIGGER IF NOT EXISTS add_message AFTER INSERT ON messages BEGIN
            INSERT INTO terms(rowid, body) VALUES(new.rowid, new.body);
        END
        """)
    try db.run("""
        CREATE TRIGGER IF NOT EXISTS update_message AFTER UPDATE ON messages BEGIN
            INSERT INTO terms(terms, rowid, body) VALUES('delete', old.rowid, old.body);
            INSERT INTO terms(rowid, body) VALUES(new.rowid, new.body);
        END
        """)
    try db.run("""
        CREATE TRIGGER IF NOT EXISTS drop_message AFTER DELETE ON messages BEGIN
            INSERT INTO terms(terms, rowid, body) VALUES('delete', old.rowid, old.body);
        END
        """)
    return db
}

private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
    String(cString: sqlite3_column_text(statement, index))
}

private func timestamp(_ statement: OpaquePointer, _ index: Int32) -> Date? { SQLiteConnection.date(statement, index) }

/// Indexed prompts, replies, and plans of one session. Dates cover only messages with timestamps.
struct MessageStats: Sendable, Equatable {
    var first: Date?
    var last: Date?
    var count: Int
    /// Messages the user wrote.
    var prompts: Int
}

actor MessageIndex {
    private let url: URL?
    private var connection: SQLiteConnection?
    private var checkpointErrors: [String: String] = [:]
    private var generation: [String: Task<String?, Never>] = [:]
    private var failure: Error?
    private var failedWrites: [String: Error] = [:]
    /// Archived sessions `backfill` couldn't read.
    private var failedReads: [String: Error] = [:]
    /// Reports the database doesn't hold yet.
    private var pendingContexts: [String: ReportedContext] = [:]
    private let archivedItems: @Sendable (String) async throws -> [ConversationItem]

    init(url: URL?, archivedItems: @escaping @Sendable (String) async throws -> [ConversationItem] = {
        try ClaudeRuntime().archivedItems($0)
    }) {
        self.url = url
        self.archivedItems = archivedItems
    }

    private func database() throws -> SQLiteConnection {
        if let connection { return connection }
        let db = try openIndex(url)
        connection = db
        return db
    }

    func backfill(_ catalog: Catalog, codexHome: URL = CodexHome.defaultURL) async {
        guard url != nil else { return }
        do {
            let ids = Set(catalog.workspaces.flatMap(\.sessions).map(\.id))
            for table in ["messages", "read_marks", "summaries", "contexts", "imports"] {
                var stale = [String]()
                try database().run("SELECT DISTINCT session FROM \(table)") { row in
                    let id = text(row, 0)
                    if !ids.contains(id) { stale.append(id) }
                    return true
                }
                for id in stale { try database().run("DELETE FROM \(table) WHERE session=?", [id]) }
            }
            try await index(catalog.archivedSessions.map(\.session))
            await importCodex(catalog) { try CodexRollouts(home: codexHome).messages(of:) }
        } catch { failure = error }
    }

    /// Repeats the part of `backfill` that failed.
    func retryBackfill(_ catalog: Catalog) async {
        guard failure != nil || !failedReads.isEmpty else { return }
        let sessions = catalog.archivedSessions.map(\.session).filter { failure != nil || failedReads[$0.id] != nil }
        do {
            try await index(sessions)
            failure = nil
        } catch { failure = error }
    }

    private func index(_ sessions: [Catalog.Session]) async throws {
        for session in sessions {
            // Claude Code writes the transcript with the first prompt.
            guard session.provider == "claude", session.hasSent != false, let source = session.sessionID, try !contains(session.id) else { continue }
            let items: [ConversationItem]
            do {
                items = try await archivedItems(source)
                failedReads[session.id] = nil
            } catch {
                failedReads[session.id] = error
                NSLog("Flock: couldn’t index archived session %@: %@", session.id, error.localizedDescription)
                continue
            }
            guard !items.isEmpty, try !contains(session.id) else { continue }
            record(.reset(items, isComplete: true), session: session.id)
        }
    }

    /// Why the messages of a session are missing or incomplete.
    func issues() -> [String: any Error] { failedReads.merging(failedWrites) { $1 } }

    enum ImportOutcome: String { case imported, empty, failed }

    /// Live indexing records only threads that load, which archived sessions never do; the rollouts hold the rest.
    /// A failure stays with its session. Only a definite outcome is stored: after an I/O or write error, the next start tries again.
    @discardableResult
    func importCodex(_ catalog: Catalog, reader: () throws -> @Sendable (String) async throws -> CodexRollouts.History)
        async -> [ImportOutcome: Int] {
        var pending = [(id: String, thread: String)]()
        var counts = [ImportOutcome: Int]()
        do {
            var done = Set<String>()
            try database().run("SELECT session FROM imports WHERE outcome='imported' OR reader>=\(CodexRollouts.version)") { row in
                done.insert(text(row, 0))
                return true
            }
            for session in catalog.workspaces.flatMap(\.sessions) where session.provider == "codex" && session.hasSent != false {
                guard let thread = session.sessionID, !done.contains(session.id), try !contains(session.id) else { continue }
                pending.append((session.id, thread))
            }
            guard !pending.isEmpty else { return counts }
            let read = try reader()
            for (id, thread) in pending {
                do {
                    if let outcome = try await importCodex(thread, session: id, read: read) { counts[outcome, default: 0] += 1 }
                } catch is CancellationError {
                    break
                } catch {
                    counts[.failed, default: 0] += 1
                    NSLog("Flock: couldn’t index Codex thread %@, next attempt at the next start: %@", thread, error.localizedDescription)
                }
            }
        } catch {
            counts[.failed] = pending.count
            NSLog("Flock: couldn’t index Codex sessions: %@", error.localizedDescription)
        }
        NSLog("Flock: indexed Codex sessions: %d imported, %d empty, %d failed",
              counts[.imported] ?? 0, counts[.empty] ?? 0, counts[.failed] ?? 0)
        return counts
    }

    /// Nil: live indexing recorded the session first.
    private func importCodex(_ thread: String, session: String,
                             read: @Sendable (String) async throws -> CodexRollouts.History) async throws -> ImportOutcome? {
        var history = CodexRollouts.History()
        var outcome = ImportOutcome.failed
        do {
            history = try await read(thread)
            outcome = .imported
        } catch let error as CodexRollouts.Failure where error.isFinal {
            NSLog("Flock: couldn’t index Codex thread %@: %@", thread, error.localizedDescription)
        }
        for file in history.oversized { NSLog("Flock: Codex thread %@: skipped a record over 16 MiB in %@", thread, file) }
        // The thread can load during the read; its live messages win.
        guard try !contains(session) else { return nil }
        let db = try database()
        try db.run("BEGIN")
        do {
            for item in history.items { try insert(item, session, db) }
            if outcome == .imported, try !contains(session) {
                outcome = .empty
                NSLog("Flock: Codex thread %@: no messages recognized in %@ (history_mode %@)", thread, history.file, history.mode ?? "none")
            }
            try db.run("INSERT OR REPLACE INTO imports VALUES(?,?,?)", [session, outcome.rawValue, String(CodexRollouts.version)])
            try db.run("COMMIT")
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
        return outcome
    }

    private func contains(_ session: String) throws -> Bool {
        var found = false
        try database().run("SELECT 1 FROM messages WHERE session=? LIMIT 1", [session]) { _ in
            found = true
            return false
        }
        return found
    }

    func record(_ update: ConversationUpdate, session: String) {
        do {
            let db = try database()
            try db.run("BEGIN")
            do {
                switch update {
                case .reset(let items, true):
                    try db.run("DELETE FROM messages WHERE session=?", [session])
                    for item in items { try insert(item, session, db) }
                case .upsert(let items):
                    for item in items { try insert(item, session, db) }
                case .remove(let ids):
                    for id in ids { try db.run("DELETE FROM messages WHERE session=? AND item=?", [session, id]) }
                default: break
                }
                try db.run("COMMIT")
                // Only a full snapshot repairs a missed edit or removal in this session.
                if case .reset(_, true) = update {
                    failedWrites[session] = nil
                    failedReads[session] = nil
                }
            } catch {
                try? db.run("ROLLBACK")
                throw error
            }
        } catch { failedWrites[session] = error }
    }

    private func insert(_ item: ConversationItem, _ session: String, _ db: SQLiteConnection) throws {
        guard !item.isProvisional, let body = item.searchText, !body.isEmpty else { return }
        let role: String = switch item.content {
        case .userPrompt: "me"
        case .plan: "plan"
        default: "assistant"
        }
        try db.run("""
            INSERT INTO messages VALUES(?,?,?,?,?)
            ON CONFLICT(session,item) DO UPDATE SET role=excluded.role, stamp=excluded.stamp, body=excluded.body
            """, [session, item.id, role, item.timestamp.map { String($0.timeIntervalSince1970) }, body])
    }

    /// Leaves out the sessions of `issues()` whose last write failed.
    func stats() throws -> [String: MessageStats] {
        if let failure { throw failure }
        var result = [String: MessageStats]()
        try database().run("""
            SELECT session, min(stamp), max(stamp), count(*), sum(role='me') FROM messages GROUP BY session
            """) { row in
            let id = text(row, 0)
            // The counts lag behind the conversation.
            guard failedWrites[id] == nil else { return true }
            result[id] = MessageStats(first: timestamp(row, 1), last: timestamp(row, 2),
                count: Int(sqlite3_column_int64(row, 3)), prompts: Int(sqlite3_column_int64(row, 4)))
            return true
        }
        return result
    }

    /// Last prompt and the last reply after the prompt, as excerpts; nil without an indexed message.
    func lastExchange(_ session: String) throws -> SessionPreview? {
        if let failure = failure ?? failedWrites[session] ?? failedReads[session] { throw failure }
        var request: String?
        var update: String?
        try database().run("SELECT role, body FROM messages WHERE session=? ORDER BY rowid DESC", [session]) { row in
            if text(row, 0) == "me" {
                request = text(row, 1)
                return false
            }
            if update == nil { update = text(row, 1) }
            return true
        }
        return request == nil && update == nil ? nil : SessionPreview(request: request, update: update)
    }

    /// Keeps the window of an earlier report where `context` has none for the same model. The next report and `contexts`
    /// repeat a failed write.
    func record(_ context: ReportedContext, session: String) {
        pendingContexts[session] = context.keepingWindow(of: pendingContexts[session])
        do { try saveContexts() }
        catch { NSLog("Flock: couldn’t save context size of %@: %@", session, error.localizedDescription) }
    }

    private func saveContexts() throws {
        guard !pendingContexts.isEmpty else { return }
        let saved = try savedContexts()
        for (session, pending) in pendingContexts {
            let context = pending.keepingWindow(of: saved[session])
            try database().run("INSERT OR REPLACE INTO contexts VALUES(?,?,?,?)",
                [session, context.tokens.map(String.init), context.window.map(String.init), context.model])
            pendingContexts[session] = nil
        }
    }

    func contexts() throws -> [String: ReportedContext] {
        try saveContexts()
        return try savedContexts()
    }

    private func savedContexts() throws -> [String: ReportedContext] {
        var result = [String: ReportedContext]()
        try database().run("SELECT session, tokens, size, model FROM contexts") { row in
            result[text(row, 0)] = ReportedContext(tokens: SQLiteConnection.integer(row, 1),
                window: SQLiteConnection.integer(row, 2), model: SQLiteConnection.text(row, 3))
            return true
        }
        return result
    }

    func items(_ session: String) throws -> [ConversationItem] {
        if let failure = failure ?? failedWrites[session] { throw failure }
        var items = [ConversationItem]()
        try database().run("SELECT item, role, stamp, body FROM messages WHERE session=? ORDER BY rowid", [session]) { row in
            let body = text(row, 3)
            let content: ConversationItem.Content = switch text(row, 1) {
            case "me": .userPrompt(UserPrompt(parts: [.typed(body)]))
            case "plan": .plan(body)
            default: .assistantText(body)
            }
            items.append(.init(id: text(row, 0), timestamp: timestamp(row, 2), content: content))
            return true
        }
        return items
    }

    func hits(_ raw: String, catalog: Catalog, workspace: String?, limit: Int) throws -> [MessageHit] {
        if let failure = failure ?? failedWrites.values.first { throw failure }
        let query = MessageQuery(raw)
        guard !query.needle.isEmpty, limit > 0 else { return [] }
        var eligible = [String: (Catalog.Workspace, Catalog.Session)]()
        for space in catalog.workspaces where workspace == nil || space.id == workspace {
            if let name = query.workspace, !space.name.localizedCaseInsensitiveContains(name) { continue }
            for session in space.sessions {
                if let archived = query.archived, archived != (session.archived == true) { continue }
                if let agent = query.agent, session.provider != agent { continue }
                eligible[session.id] = (space, session)
            }
        }
        let trigram = query.needle.unicodeScalars.count >= 3
        let predicate = trigram ? "rowid IN (SELECT rowid FROM terms WHERE terms MATCH ?)" : "contains_literal(body, ?)"
        let phrase = "\"" + query.needle.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        var values: [String?] = [trigram ? phrase : query.needle]
        var sql = """
            WITH matches AS (
                SELECT rowid AS id, count(*) OVER (PARTITION BY session) AS total,
                    row_number() OVER (PARTITION BY session ORDER BY stamp DESC, rowid DESC) AS ordinal
                FROM messages WHERE
            """ + " " + predicate
        if let user = query.user { sql += user ? " AND role='me'" : " AND role!='me'" }
        if let after = query.after {
            sql += " AND stamp>=?"
            values.append(String(after.timeIntervalSince1970))
        }
        sql += """
            ) SELECT session,item,stamp,body,total FROM matches JOIN messages ON messages.rowid=matches.id
            WHERE ordinal=1 ORDER BY stamp DESC,id DESC
            """
        var results = [MessageHit]()
        try database().run(sql, values) { row in
            let id = text(row, 0)
            guard let (space, session) = eligible[id] else { return true }
            let body = text(row, 3)
            let start = body.range(of: query.needle, options: .caseInsensitive)?.lowerBound ?? body.startIndex
            let prefix = body[..<start].suffix(60)
            let excerpt = (prefix.startIndex == body.startIndex ? "" : "…") + prefix + body[start...].prefix(140)
            results.append(MessageHit(sessionID: id, workspaceID: space.id, title: session.name,
                workspace: space.name, provider: session.provider.flatMap(Provider.init)?.name ?? "",
                archived: session.archived == true, itemID: text(row, 1), date: timestamp(row, 2),
                excerpt: String(excerpt), needle: query.needle, count: Int(sqlite3_column_int(row, 4))))
            return results.count < limit
        }
        return results
    }
}

extension MessageIndex {
    func markRead(session: String, end: String) {
        do {
            try database().run("""
                INSERT INTO read_marks(session,latest) VALUES(?,?)
                ON CONFLICT(session) DO UPDATE SET previous=latest, latest=excluded.latest WHERE latest<>excluded.latest
                """, [session, end])
            checkpointErrors[session] = nil
        } catch {
            checkpointErrors[session] = "Couldn’t save reading position: \(error.localizedDescription)"
        }
    }

    private func readBoundary(_ session: String, latest: String?) throws -> String? {
        var boundary: String?
        try database().run("SELECT latest,previous FROM read_marks WHERE session=?", [session]) { row in
            let current = text(row, 0)
            if current != latest { boundary = current }
            else if sqlite3_column_type(row, 1) != SQLITE_NULL { boundary = text(row, 1) }
            return false
        }
        return boundary
    }

    func activity(session: String, timeline: ActivityTimeline, chat: FlockUpdate.Chat,
                  scope: ActivityScope, generate: Bool, page: Int = 0,
                  policy: LocalGeneration? = nil,
                  summarize: @escaping @Sendable (String) async -> String? = SessionPreview.summarize) async -> SessionActivityReport {
        let key = switch scope {
        case .catchUp: LocalGeneration.Key.catchUp
        case .digest: LocalGeneration.Key.digest
        case .preview: LocalGeneration.Key.summaries
        }
        var mode: LocalGeneration { policy ?? .current(key) }
        let preview = SessionPreview(chat: chat)
        let conversation = chat.conversation ?? Conversation()
        var boundary: String?
        var readIssue: String?
        if scope == .catchUp {
            let latest = timeline.hasOpenTurn(conversation) ? nil : timeline.latest(conversation)
            readIssue = checkpointErrors[session]
            do { boundary = try readBoundary(session, latest: latest) }
            catch { readIssue = "Couldn’t load reading position: \(error.localizedDescription)" }
        }
        let unseen = timeline.count(conversation, since: boundary)
        let hasReadBoundary = unseen < timeline.ends.count
        let window = timeline.window(conversation, count: unseen, page: scope == .catchUp ? page : 0)
        var turns = window.turns
        if turns.isEmpty, timeline.ends.isEmpty, let reply = preview.update {
            turns = [ActivityTurn(request: preview.request, update: reply)]
        }
        var covered = turns.count
        let facts = turns.suffix(4).compactMap(\.activity).joined(separator: " • ")
        var summary: String?
        if mode != .off, !turns.isEmpty, turns.contains(where: { $0.update != nil || $0.tools > 0 }) {
            // Reuse completed groups as context. Never schedule a transcript-wide backfill.
            var groups = turns.chunkInputs()
            if let latest = groups.popLast() {
                var prefix: String?
                if let earlier = groups.last {
                    prefix = await cached(session, input: earlier, generate: generate && mode.allowed, summarize: summarize)
                    if prefix == nil { covered -= 4 }
                }
                let input = (prefix.map { "Earlier: \($0)\n" } ?? "") + latest
                summary = await cached(session, input: input, generate: generate && mode.allowed, summarize: summarize)
            }
        }
        return SessionActivityReport(session: session, turns: timeline.ends.count, unseen: unseen,
                                     hasReadBoundary: hasReadBoundary, readIssue: readIssue, covered: covered,
                                     page: window.page, earlier: window.earlier,
                                     exchanges: scope == .catchUp ? turns.map {
                                         .init(request: $0.request, update: $0.update)
                                     } : [],
                                     activity: SessionPreview.excerpt(facts, bytes: 580),
                                     summary: mode == .off ? nil : summary, preview: preview)
    }

    private func cached(_ session: String, input: String, generate: Bool,
                        summarize: @escaping @Sendable (String) async -> String?) async -> String? {
        // Earlier cached summaries lost paragraph breaks. Refresh only on demand.
        let source = "v2:" + Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
        var existing: String?
        try? database().run("SELECT body FROM summaries WHERE session=? AND source=?", [session, source]) { row in
            existing = text(row, 0)
            return false
        }
        guard existing == nil, generate, !Task.isCancelled else { return existing }
        let key = session + source
        if let task = generation[key] { return await task.value }
        let task = Task(priority: .utility) { await summarize(input) }
        generation[key] = task
        defer { generation[key] = nil }
        guard let body = await task.value else { return nil }
        try? database().run("INSERT OR REPLACE INTO summaries VALUES(?,?,?)", [session, source, body])
        try? database().run("""
            DELETE FROM summaries WHERE session=? AND rowid NOT IN
            (SELECT rowid FROM summaries WHERE session=? ORDER BY rowid DESC LIMIT 32)
            """, [session, session])
        return body
    }
}
