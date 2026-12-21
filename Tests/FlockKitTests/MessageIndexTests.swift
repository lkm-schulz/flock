import AgentKit
@testable import FlockKit
import Foundation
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
        await #expect(throws: (any Error).self) {
            try await index.hits("withdrawn", catalog: catalog, workspace: nil, limit: 1)
        }
        try #require(sqlite3_exec(handle, "DROP TRIGGER fail", nil, nil, nil) == SQLITE_OK)
        await index.record(.reset([], isComplete: true), session: id)
        #expect(try await index.hits("withdrawn", catalog: catalog, workspace: nil, limit: 1).isEmpty)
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
}
