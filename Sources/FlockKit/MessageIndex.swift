import AgentKit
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

private final class Database {
    let handle: OpaquePointer

    init(_ url: URL?) throws {
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var db: OpaquePointer?
        guard sqlite3_open(url?.path ?? ":memory:", &db) == SQLITE_OK, let db else {
            defer { sqlite3_close(db) }
            throw RuntimeError("Search index: " + String(cString: sqlite3_errmsg(db)))
        }
        handle = db
        // FTS5 needs three scalars. SQLite lower() only handles ASCII.
        guard sqlite3_create_function_v2(db, "contains_literal", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, args in
            guard let args, let body = sqlite3_value_text(args[0]), let query = sqlite3_value_text(args[1]) else {
                sqlite3_result_int(context, 0)
                return
            }
            let match = String(cString: body).range(of: String(cString: query), options: [.caseInsensitive, .literal])
            sqlite3_result_int(context, match == nil ? 0 : 1)
        }, nil, nil, nil) == SQLITE_OK else {
            throw RuntimeError("Search index: " + String(cString: sqlite3_errmsg(db)))
        }
        try run("""
            CREATE TABLE IF NOT EXISTS messages (
                session TEXT, item TEXT, role TEXT, stamp REAL, body TEXT, UNIQUE(session, item)
            )
            """)
        try run("CREATE VIRTUAL TABLE IF NOT EXISTS terms USING fts5(body, content='messages', tokenize='trigram')")
        try run("""
            CREATE TRIGGER IF NOT EXISTS add_message AFTER INSERT ON messages BEGIN
                INSERT INTO terms(rowid, body) VALUES(new.rowid, new.body);
            END
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS update_message AFTER UPDATE ON messages BEGIN
                INSERT INTO terms(terms, rowid, body) VALUES('delete', old.rowid, old.body);
                INSERT INTO terms(rowid, body) VALUES(new.rowid, new.body);
            END
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS drop_message AFTER DELETE ON messages BEGIN
                INSERT INTO terms(terms, rowid, body) VALUES('delete', old.rowid, old.body);
            END
            """)
    }

    deinit { sqlite3_close(handle) }

    func run(_ sql: String, _ values: [String?] = [], row: (OpaquePointer) -> Bool = { _ in true }) throws {
        var stmt: OpaquePointer?
        let error = { RuntimeError("Search index: " + String(cString: sqlite3_errmsg(self.handle))) }
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            let result = sqlite3_bind_text(stmt, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard result == SQLITE_OK else { throw error() }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW: if !row(stmt) { return }
            default: throw error()
            }
        }
    }
}

private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
    String(cString: sqlite3_column_text(statement, index))
}

private func timestamp(_ statement: OpaquePointer, _ index: Int32) -> Date? {
    sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
}

actor MessageIndex {
    private let url: URL?
    private var connection: Database?
    private var failure: Error?
    private var failedWrites: [String: Error] = [:]

    init(url: URL?) { self.url = url }

    private func database() throws -> Database {
        if let connection { return connection }
        let db = try Database(url)
        connection = db
        return db
    }

    func backfill(_ catalog: Catalog) async {
        guard url != nil else { return }
        let reader = ClaudeRuntime()
        do {
            let ids = Set(catalog.workspaces.flatMap(\.sessions).map(\.id))
            var deleted = [String]()
            try database().run("SELECT DISTINCT session FROM messages") { row in
                let id = text(row, 0)
                if !ids.contains(id) { deleted.append(id) }
                return true
            }
            for id in deleted { try database().run("DELETE FROM messages WHERE session=?", [id]) }
            for entry in catalog.archivedSessions {
                let session = entry.session
                guard session.provider == "claude", let source = session.sessionID,
                      try !contains(session.id) else { continue }
                let items: [ConversationItem]
                do { items = try await reader.archivedItems(source) }
                catch {
                    NSLog("Flock: couldn’t index archived session %@: %@", session.id, error.localizedDescription)
                    continue
                }
                guard !items.isEmpty, try !contains(session.id) else { continue }
                record(.reset(items, isComplete: true), session: session.id)
            }
        } catch { failure = error }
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
                if case .reset(_, true) = update { failedWrites[session] = nil }
            } catch {
                try? db.run("ROLLBACK")
                throw error
            }
        } catch { failedWrites[session] = error }
    }

    private func insert(_ item: ConversationItem, _ session: String, _ db: Database) throws {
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
