import AgentKit
import CodexKit
import FileStoreKit
@testable import FlockKit
import Foundation
import os
import SQLite3
import Testing

@Suite struct MessageIndexTests {
    let id = "Flock/chat"
    var catalog: Catalog {
        let session = Catalog.Session(id: id, name: "Chat", directory: nil, provider: "codex", terminalID: "", status: "done")
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Flock/project", name: "Project", sessions: [session])]
        return catalog
    }

    @Test func persistsGroupedMatchesAndFiltersByCurrentMetadata() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let index = MessageIndex(url: url)
        let prompt = ConversationItem(id: "q", timestamp: Date(timeIntervalSince1970: 1),
            content: .userPrompt(.init(parts: [.typed("Open Foo.swift")])))
        let reply = ConversationItem(id: "a", timestamp: Date(timeIntervalSince1970: 2), content: .assistantText("In Foo.swift"))
        await index.record(.reset([prompt, reply], isComplete: true), session: id)
        let reopened = MessageIndex(url: url)
        var archived = catalog
        archived.workspaces[0].sessions[0].archived = true
        let hits = try await reopened.hits("oo.SW is:archived workspace:project agent:codex", catalog: archived, workspace: nil, limit: 2)
        #expect(hits.map(\.count) == [2])
        #expect(hits.first?.itemID == "a")
        #expect(try await reopened.items(id) == [prompt, reply])
        let user = try await reopened.hits("from:me \"open foo\"", catalog: catalog, workspace: "Flock/project", limit: 1)
        #expect(user.first?.itemID == "q")
        for query in ["agent:claude foo", "is:archived foo", "after:2020-01-01 foo", "workspace:other foo"] {
            #expect(try await reopened.hits(query, catalog: catalog, workspace: nil, limit: 1).isEmpty)
        }
    }

    @Test func statsAndLastExchangeCoverOneSession() async throws {
        let index = MessageIndex(url: nil)
        let first = Date(timeIntervalSince1970: 1)
        let last = Date(timeIntervalSince1970: 3)
        let items = [
            ConversationItem(id: "old", timestamp: first, content: .userPrompt(.init(parts: [.typed("Old")]))),
            ConversationItem(id: "a", timestamp: last, content: .assistantText("Old reply")),
            ConversationItem(id: "q", content: .userPrompt(.init(parts: [.typed("New")]))),
        ]
        await index.record(.upsert(items), session: id)
        await index.record(.upsert([.init(id: "a", content: .assistantText("Other"))]), session: "other")
        #expect(try await index.stats()[id] == MessageStats(first: first, last: last, count: 3, prompts: 2))
        #expect(try await index.lastExchange(id) == SessionPreview(request: "New", update: nil))
        await index.record(.upsert([.init(id: "r1", content: .assistantText("Working")), .init(id: "r2", content: .plan("Plan"))]), session: id)
        #expect(try await index.lastExchange(id) == SessionPreview(request: "New", update: "Plan"))
        #expect(try await index.lastExchange("missing") == nil)
    }

    @Test func literalPhrasesAndShortUnicodeTerms() async throws {
        let index = MessageIndex(url: nil)
        let reply = ConversationItem(id: "a", content: .assistantText("ÖL is:archived https://example.test"))
        await index.record(.upsert([reply]), session: id)
        for query in ["öl", "\"is:archived\"", "\"https://example.test\""] {
            let hits = try await index.hits(query, catalog: catalog, workspace: nil, limit: 1)
            #expect(hits.first?.itemID == "a")
        }
    }

    @Test func unrelatedWritesCannotHideFailedRemoval() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let index = MessageIndex(url: url)
        let item = ConversationItem(id: "a", content: .assistantText("withdrawn"))
        await index.record(.upsert([item]), session: id)
        var handle: OpaquePointer?
        try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let trigger = "CREATE TRIGGER fail BEFORE DELETE ON messages BEGIN SELECT RAISE(ABORT,'failed'); END"
        try #require(sqlite3_exec(handle, trigger, nil, nil, nil) == SQLITE_OK)
        await index.record(.remove(["a"]), session: id)
        await index.record(.upsert([item]), session: "other")
        #expect(await index.issues()[id] != nil)
        #expect(try await index.stats()[id] == nil)
        await #expect(throws: (any Error).self) {
            try await index.hits("withdrawn", catalog: catalog, workspace: nil, limit: 1)
        }
        try #require(sqlite3_exec(handle, "DROP TRIGGER fail", nil, nil, nil) == SQLITE_OK)
        await index.record(.reset([], isComplete: true), session: id)
        #expect(try await index.hits("withdrawn", catalog: catalog, workspace: nil, limit: 1).isEmpty)
    }

    @Test func repeatsFailedContextWrite() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let index = MessageIndex(url: url)
        _ = try await index.contexts()
        let other = try SQLiteConnection(url, subject: "Test")
        try other.run("CREATE TRIGGER fail BEFORE INSERT ON contexts BEGIN SELECT RAISE(ABORT,'failed'); END")
        await index.record(.init(tokens: 10, window: 100, model: "a"), session: id)
        await index.record(.init(tokens: 20, window: nil, model: "a"), session: id)
        await #expect(throws: SQLiteError.self) { try await index.contexts() }
        try other.run("DROP TRIGGER fail")
        #expect(try await index.contexts()[id] == .init(tokens: 20, window: 100, model: "a"))
        #expect(try await MessageIndex(url: url).contexts()[id] == .init(tokens: 20, window: 100, model: "a"))
    }

    @Test func repeatsFailedBackfill() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let isReadable = OSAllocatedUnfairLock(initialState: false)
        let index = MessageIndex(url: directory.appending(path: "messages.sqlite")) { _ in
            guard isReadable.withLock({ $0 }) else { throw CocoaError(.fileReadNoPermission) }
            return [ConversationItem(id: "a", content: .assistantText("Reply"))]
        }
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Flock/project", name: "Project", sessions: [
            .init(id: id, name: "Chat", directory: nil, provider: "claude", sessionID: "s", terminalID: "", status: "done", archived: true),
        ])]
        await index.backfill(catalog)
        #expect(await index.issues()[id] is CocoaError)
        #expect(try await index.stats()[id] == nil)
        await #expect(throws: CocoaError.self) { try await index.lastExchange(id) }
        isReadable.withLock { $0 = true }
        await index.retryBackfill(catalog)
        #expect(await index.issues().isEmpty)
        #expect(try await index.stats()[id]?.count == 1)
    }

    @Test func removesStaleSearchTerms() async throws {
        let index = MessageIndex(url: nil)
        let reply = ConversationItem(id: "a", content: .assistantText("before"))
        await index.record(.upsert([reply]), session: id)
        await index.record(.upsert([.init(id: "a", content: .assistantText("after"))]), session: id)
        #expect(try await index.hits("before", catalog: catalog, workspace: nil, limit: 1).isEmpty)
        #expect(try await index.hits("af", catalog: catalog, workspace: nil, limit: 1).count == 1)
        await index.record(.remove(["a"]), session: id)
        #expect(try await index.hits("after", catalog: catalog, workspace: nil, limit: 1).isEmpty)
    }

    private func rollout(_ replies: [String: String], thread: String, home: URL) throws {
        var lines = [#"{"type":"session_meta","payload":{"id":"\#(thread)"}}"#]
        for (id, text) in replies.sorted(by: { $0.key < $1.key }) {
            lines.append(#"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"\#(thread)","item":{"type":"AgentMessage","id":"\#(id)","content":[{"type":"Text","text":"\#(text)"}]},"started_at_ms":2000}}"#)
        }
        let directory = home.appending(path: "sessions/2026/01/01")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: directory.appending(path: "rollout-2026-01-01T00-00-00-\(thread).jsonl"))
    }

    private func archived(_ threads: [String]) -> Catalog {
        var catalog = catalog
        catalog.workspaces[0].sessions = threads.map {
            var session = Catalog.Session(id: "Flock/" + $0, name: $0, directory: nil, provider: "codex", terminalID: "", status: "done")
            session.sessionID = $0
            session.archived = true
            return session
        }
        return catalog
    }

    @Test func importsArchivedCodexSessionsOnce() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try rollout(["a": "imported reply", "b": "second"], thread: "gap", home: directory)
        try rollout(["a": "outside the catalog"], thread: "cli", home: directory)
        try rollout(["a": "from the file"], thread: "live", home: directory)
        let catalog = archived(["gap", "live", "missing"])
        let index = MessageIndex(url: url)
        let live = ConversationItem(id: "a", content: .assistantText("from the app-server"))
        await index.record(.upsert([live]), session: "Flock/live")
        await index.backfill(catalog, codexHome: directory)
        #expect(try await index.items("Flock/gap").map(\.id) == ["a", "b"])
        #expect(try await index.items("Flock/live") == [live])
        #expect(try await index.items("Flock/cli").isEmpty)
        #expect(try await index.hits("imported", catalog: catalog, workspace: nil, limit: 5).map(\.sessionID) == ["Flock/gap"])

        // A later start reads neither the missing nor the imported session again.
        try rollout(["a": "too late"], thread: "missing", home: directory)
        try rollout(["c": "rewritten"], thread: "gap", home: directory)
        let restarted = MessageIndex(url: url)
        await restarted.record(.remove(["a", "b"]), session: "Flock/gap")
        await restarted.backfill(catalog, codexHome: directory)
        #expect(try await restarted.items("Flock/missing").isEmpty)
        #expect(try await restarted.items("Flock/gap").isEmpty)
    }

    @Test func resumingAnImportedSessionAddsNoDuplicates() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try rollout(["a": "reply"], thread: "gap", home: directory)
        let index = MessageIndex(url: directory.appending(path: "messages.sqlite"))
        await index.backfill(archived(["gap"]), codexHome: directory)
        let imported = try await index.items("Flock/gap")
        #expect(imported == [.init(id: "a", timestamp: Date(timeIntervalSince1970: 2), content: .assistantText("reply"))])
        await index.record(.upsert(imported), session: "Flock/gap")
        #expect(try await index.items("Flock/gap") == imported)
    }

    private func history(_ text: String) -> CodexRollouts.History {
        var history = CodexRollouts.History()
        history.items = [.init(id: "a", content: .assistantText(text))]
        return history
    }

    @Test func importsOpenSessionsButNotEmptyOnes() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for thread in ["open", "unsent"] { try rollout(["a": thread], thread: thread, home: directory) }
        var catalog = archived(["open", "unsent"])
        catalog.workspaces[0].sessions[0].archived = false
        catalog.workspaces[0].sessions[1].hasSent = false
        let index = MessageIndex(url: directory.appending(path: "messages.sqlite"))
        await index.backfill(catalog, codexHome: directory)
        #expect(try await index.items("Flock/open").map(\.id) == ["a"])
        #expect(try await index.items("Flock/unsent").isEmpty)
    }

    @Test func liveMessagesWinOverAReadInProgress() async throws {
        let index = MessageIndex(url: nil)
        let live = ConversationItem(id: "live", content: .assistantText("from the app-server"))
        let imported = history("from the file")
        let counts = await index.importCodex(archived(["t"])) {
            { _ in
                await index.record(.upsert([live]), session: "Flock/t")
                return imported
            }
        }
        #expect(counts.isEmpty)
        #expect(try await index.items("Flock/t") == [live])
    }

    @Test func inaccessibleRolloutsAreReadAtTheNextStart() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let home = directory.appending(path: "home")
        let catalog = archived(["t"])
        let index = MessageIndex(url: url)
        await index.backfill(catalog, codexHome: home)
        #expect(try await index.items("Flock/t").isEmpty)

        let elsewhere = directory.appending(path: "elsewhere")
        try rollout(["a": "reply"], thread: "t", home: elsewhere)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appending(path: "sessions"),
                                                   withDestinationURL: elsewhere.appending(path: "sessions"))
        let file = elsewhere.appending(path: "sessions/2026/01/01/rollout-2026-01-01T00-00-00-t.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        await MessageIndex(url: url).backfill(catalog, codexHome: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let restarted = MessageIndex(url: url)
        await restarted.backfill(catalog, codexHome: home)
        #expect(try await restarted.items("Flock/t").map(\.id) == ["a"])
    }

    @Test func cancellationLeavesTheRestForTheNextStart() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for thread in ["s", "t"] { try rollout(["a": "reply"], thread: thread, home: directory) }
        let index = MessageIndex(url: directory.appending(path: "messages.sqlite"))
        let catalog = archived(["s", "t"])
        let counts = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await index.importCodex(catalog) { try CodexRollouts(home: directory).messages(of:) }
        }.value
        #expect(counts.isEmpty)
        #expect(await index.importCodex(catalog) { try CodexRollouts(home: directory).messages(of:) } == [.imported: 2])
    }

    @Test func storesOutcomeAndReaderVersion() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try rollout(["a": "reply"], thread: "full", home: directory)
        try rollout([:], thread: "legacy", home: directory)
        let catalog = archived(["full", "legacy", "missing"])
        let index = MessageIndex(url: url)
        let read = { @Sendable in try CodexRollouts(home: directory).messages(of:) }
        #expect(await index.importCodex(catalog, reader: read) == [.imported: 1, .empty: 1, .failed: 1])
        #expect(await index.importCodex(catalog, reader: read).isEmpty)

        // As left by an older reader: only sessions without messages are read again.
        await index.record(.remove(["a"]), session: "Flock/full")
        try execute("UPDATE imports SET reader=reader-1", at: url)
        for thread in ["full", "legacy", "missing"] { try rollout(["b": "new"], thread: thread, home: directory) }
        #expect(await index.importCodex(catalog, reader: read) == [.imported: 2])
        #expect(try await index.items("Flock/full").isEmpty)
    }

    @Test func aSessionBackInTheCatalogIsReadAgain() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try rollout(["a": "reply"], thread: "t", home: directory)
        let index = MessageIndex(url: directory.appending(path: "messages.sqlite"))
        await index.backfill(archived(["t"]), codexHome: directory)
        await index.backfill(archived([]), codexHome: directory)
        #expect(try await index.items("Flock/t").isEmpty)
        await index.backfill(archived(["t"]), codexHome: directory)
        #expect(try await index.items("Flock/t").map(\.id) == ["a"])
    }

    @Test func aFailedImportWriteStaysWithItsSession() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        for thread in ["bad", "good"] { try rollout(["a": "reply"], thread: thread, home: directory) }
        let catalog = archived(["bad", "good"])
        let index = MessageIndex(url: url)
        _ = try await index.items("Flock/bad")
        try execute("""
            CREATE TRIGGER deny BEFORE INSERT ON messages WHEN new.session='Flock/bad'
            BEGIN SELECT RAISE(ABORT, 'denied'); END
            """, at: url)
        await index.backfill(catalog, codexHome: directory)
        #expect(try await index.hits("reply", catalog: catalog, workspace: nil, limit: 5).map(\.sessionID) == ["Flock/good"])
        #expect(try await index.stats().keys.sorted() == ["Flock/good"])
        #expect(try await index.items("Flock/bad").isEmpty)
        try execute("DROP TRIGGER deny", at: url)
        await index.backfill(catalog, codexHome: directory)
        #expect(try await index.items("Flock/bad").map(\.id) == ["a"])
    }

    @Test func importLeavesReadMarksAndSummariesUnchanged() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try rollout(["a": "reply"], thread: "t", home: directory)
        try rollout(["a": "reply"], thread: "unmarked", home: directory)
        let index = MessageIndex(url: url)
        await index.markRead(session: "Flock/t", end: "first")
        await index.markRead(session: "Flock/t", end: "second")
        try execute("INSERT INTO summaries VALUES('Flock/t','source','body')", at: url)
        await index.backfill(archived(["t", "unmarked"]), codexHome: directory)
        #expect(try await index.items("Flock/t").count == 1)
        #expect(try rows("SELECT session,latest,previous FROM read_marks", at: url) == [["Flock/t", "second", "first"]])
        #expect(try rows("SELECT session,source,body FROM summaries", at: url) == [["Flock/t", "source", "body"]])
    }

    private func execute(_ sql: String, at url: URL) throws { _ = try rows(sql, at: url) }

    private func rows(_ sql: String, at url: URL) throws -> [[String]] {
        var db: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(db)
        }
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        try #require(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
        var rows = [[String]]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append((0..<sqlite3_column_count(statement)).map {
                sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? "NULL"
            })
            case SQLITE_DONE: return rows
            default: throw RuntimeError(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
