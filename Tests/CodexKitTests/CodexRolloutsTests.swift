import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

/// `rollout-history`: rollouts and the `thread/turns/list` replies of Codex 0.180.0 for them.
@Suite struct CodexRolloutsTests {
    private static let thread = "01b00000-0000-7000-8000-000000000001"
    private static let fork = "01b00000-0000-7000-8000-000000000003"

    private let fixture: URL

    init() throws {
        fixture = try #require(Bundle.module.url(forResource: "rollout-history", withExtension: nil, subdirectory: "Fixtures"))
    }

    /// What the message index stores of an item.
    private struct Row: Equatable {
        var id: String
        var stamp: Date?
        var text: String
        var isPrompt: Bool

        init?(_ item: ConversationItem) {
            guard let text = item.searchText else { return nil }
            (id, stamp, self.text) = (item.id, item.timestamp, text)
            isPrompt = if case .userPrompt = item.content { true } else { false }
        }
    }

    @Test(arguments: [("reverted", thread), ("fork", fork)])
    func matchesLiveHistory(_ name: String, _ threadID: String) async throws {
        let replies = try JSONValue.parse(Data(contentsOf: fixture.appending(path: "history.json")))
        let turns = try #require(replies[name]).decode(WirePage<WireTurn>.self).data
        var live = ThreadConversation()
        _ = live.loadHistory(turns, isComplete: true)
        let expected = live.items.compactMap(Row.init)
        #expect(expected.count == 6)
        #expect(try await CodexRollouts(home: fixture).messages(of: threadID).items.compactMap(Row.init) == expected)
    }

    private func write(_ lines: [String], thread: String, to home: URL,
                       in folder: String = "sessions/2026/01/01") throws {
        let directory = home.appending(path: folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(lines.joined(separator: "\n").utf8)
            .write(to: directory.appending(path: "rollout-2026-01-01T00-00-00-\(thread).jsonl"))
    }

    private func meta(_ id: String, base: String = "null") -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","history_base":\#(base)}}"#
    }

    private func reply(_ id: String, thread: String, text: String) -> String {
        #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"\#(thread)","item":{"type":"AgentMessage","id":"\#(id)","content":[{"type":"Text","text":"\#(text)"}]}}}"#
    }

    @Test func skipsBrokenForeignAndUnfinishedRecords() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        // Longer than one read, so the records cross chunk boundaries.
        let long = String(repeating: "x", count: 600_000)
        try write([
            meta("t"), reply("a", thread: "t", text: "old"), #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage""#,
            reply("child", thread: "other", text: "subagent"), reply("b", thread: "t", text: long),
            reply("a", thread: "t", text: "new"), reply("unfinished", thread: "t", text: "no newline"),
        ], thread: "t", to: home)
        let items = try await CodexRollouts(home: home).messages(of: "t").items
        #expect(items.map(\.id) == ["a", "b"])
        #expect(items.map(\.searchText) == ["new", long])
    }

    @Test func reportsMissingTruncatedAndCircularHistory() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try write([meta("base"), ""], thread: "base", to: home)
        try write([meta("lost", base: #"{"thread_id":"gone","end_byte_offset":1}"#), ""], thread: "lost", to: home)
        try write([meta("cut", base: #"{"thread_id":"base","end_byte_offset":9999}"#), ""], thread: "cut", to: home)
        try write([meta("loop", base: #"{"thread_id":"loop","end_byte_offset":1}"#), ""], thread: "loop", to: home)
        try write([], thread: "empty", to: home)
        try write(["{\"type\":\"session_meta\",\"payload\":{\"id\":7,\"text\":\"secret\"}}", ""], thread: "shape", to: home)
        try write(["secret", ""], thread: "text", to: home)
        let rollouts = try CodexRollouts(home: home)
        for (thread, reason) in ["absent": "not found", "lost": "history_base", "cut": "truncated", "loop": "circular",
                                 "empty": "no complete record", "shape": "invalid payload.id", "text": "invalid JSON"] {
            let failure = await #expect(throws: CodexRollouts.Failure.self) { try await rollouts.messages(of: thread) }
            #expect(failure?.isFinal == true)
            let message = try #require(failure?.errorDescription)
            #expect(message.contains(reason) && !message.contains("secret"), "\(message)")
            if thread != "absent" { #expect(message.contains("-\(thread == "cut" ? "base" : thread).jsonl"), "\(message)") }
        }
    }

    @Test func readsThreadsArchivedInCodex() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = [meta("base"), reply("a", thread: "base", text: "inherited"), ""]
        let end = base.joined(separator: "\n").utf8.count
        try write(base, thread: "base", to: home, in: "archived_sessions")
        try write([meta("fork", base: #"{"thread_id":"base","end_byte_offset":\#(end)}"#),
                   reply("b", thread: "fork", text: "own"), ""], thread: "fork", to: home)
        let rollouts = try CodexRollouts(home: home)
        #expect(try await rollouts.messages(of: "base").items.map(\.id) == ["a"])
        #expect(try await rollouts.messages(of: "fork").items.map(\.id) == ["a", "b"])
    }

    @Test func reportsSkippedOversizedRecords() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let huge = String(repeating: "x", count: 17 << 20)
        try write([meta("t"), reply("a", thread: "t", text: "before"), reply("huge", thread: "t", text: huge),
                   reply("b", thread: "t", text: "after"), ""], thread: "t", to: home)
        let history = try await CodexRollouts(home: home).messages(of: "t")
        #expect(history.items.map(\.id) == ["a", "b"])
        #expect(history.oversized == ["rollout-2026-01-01T00-00-00-t.jsonl"])
    }

    @Test func separatesInaccessibleFilesFromFinalFailures() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let file = home.appending(path: "sessions/2026/01/01/rollout-2026-01-01T00-00-00-t.jsonl")
        let day = file.deletingLastPathComponent()
        func permit(_ url: URL, _ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        defer {
            try? permit(day, 0o700)
            try? FileManager.default.removeItem(at: home)
        }
        func listing() -> CodexRollouts.Failure? {
            #expect(throws: CodexRollouts.Failure.self) { try CodexRollouts(home: home) }
        }
        #expect(listing()?.isFinal == false)
        try write([meta("t"), ""], thread: "t", to: home)
        try permit(file, 0)
        let rollouts = try CodexRollouts(home: home)
        let failure = await #expect(throws: CodexRollouts.Failure.self) { try await rollouts.messages(of: "t") }
        #expect(failure?.isFinal == false)
        #expect(failure?.errorDescription?.contains(file.lastPathComponent) == true)
        try permit(day, 0)
        #expect(listing()?.isFinal == false)
        try permit(day, 0o700)
        // An archive on a missing volume, not an archive that does not exist yet.
        try FileManager.default.createSymbolicLink(at: home.appending(path: "archived_sessions"),
                                                   withDestinationURL: home.appending(path: "gone"))
        #expect(listing()?.isFinal == false)
    }
}
