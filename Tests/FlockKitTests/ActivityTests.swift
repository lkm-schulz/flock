import AgentKit
@testable import FlockKit
import Foundation
import Testing

private actor ModelProbe {
    var inputs: [String] = []

    func generate(_ input: String) async -> String? {
        inputs.append(input)
        try? await Task.sleep(for: .milliseconds(10))
        return "Result \(inputs.count)"
    }
}

struct ActivityTests {
    private func turn(_ n: Int) -> [ConversationItem] {
        [
            .init(id: "q\(n)", content: .userPrompt(.init(parts: [.typed("Request \(n)")]))),
            .init(id: "t\(n)", content: .tool(.init(id: "tool\(n)", name: "Bash",
                kind: .command(.init(command: "swift test", exitCode: 1)), status: .failed, output: "private log"))),
            .init(id: "a\(n)", content: .assistantText("Answer \(n)")),
            .init(id: "e\(n)", content: .turnEnded(.init()))
        ]
    }

    @Test func catchUpPersistsReadBoundaryAndDropsRewoundTurns() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = MessageIndex(url: url)
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset(turn(1), isComplete: true)), previousStatus: "idle")
        let first = try #require(runtime.chat.conversation)
        await store.markRead(session: "s", end: try #require(runtime.timeline.latest(first)))
        runtime.apply(.conversation(.upsert(turn(2))), previousStatus: "working")
        let second = try #require(runtime.chat.conversation)
        await store.markRead(session: "s", end: try #require(runtime.timeline.latest(second)))
        let model = ModelProbe()
        let reopened = MessageIndex(url: url)
        let report = await reopened.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
            scope: .catchUp, generate: true, policy: .always, summarize: model.generate)
        #expect(report.turns == 2)
        #expect(report.unseen == 1)
        #expect(report.activity?.contains("swift (exit 1)") == true)
        #expect(report.activity?.contains("1 failed") == true)
        let input = try #require(await model.inputs.first)
        #expect(input.contains("Request 2"))
        #expect(!input.contains("private log"))
        #expect(!input.contains("Request 1"))
        runtime.apply(.conversation(.remove(Set(turn(2).map(\.id)))), previousStatus: "done")
        let rewound = await reopened.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
            scope: .catchUp, generate: false, policy: .always)
        #expect(rewound.turns == 1)
        #expect(rewound.summary == nil)
    }

    @Test func replayWithNewIDsAndMissingEndEventsPreservesReadPosition() throws {
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset(turn(1), isComplete: true)), previousStatus: "idle")
        let live = try #require(runtime.chat.conversation)
        let marker = try #require(runtime.timeline.latest(live))
        var items = (turn(1) + turn(2)).filter { item in
            if case .turnEnded = item.content { return false }
            return true
        }
        for index in items.indices { items[index].id = UUID().uuidString }
        runtime.apply(.conversation(.reset(items, isComplete: true)), previousStatus: "idle")
        let replay = try #require(runtime.chat.conversation)
        #expect(runtime.timeline.ends.count == 2)
        #expect(runtime.timeline.count(replay, since: marker) == 1)
        #expect(runtime.timeline.window(replay, count: 1, page: 0).turns.first?.request == "Request 2")
    }

    @Test func longHistoryDoesNotBackfillOrGenerateOnLookup() async {
        let index = MessageIndex(url: nil)
        let model = ModelProbe()
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset((1...1000).flatMap(turn), isComplete: true)), previousStatus: "idle")

        let report = await index.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
            scope: .preview, generate: false, policy: .always, summarize: model.generate)
        #expect(report.turns == 1000)
        #expect(report.preview.update == "Answer 1000")
        #expect(await model.inputs.isEmpty)
        let summary = await index.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
            scope: .digest, generate: true, policy: .always, summarize: model.generate)
        #expect(summary.summary == "Result 2")
        #expect(await model.inputs.allSatisfy { $0.utf8.count < 3000 })
    }

    @Test func groupsReuseResultsAcrossScopesAndRestarts() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let index = MessageIndex(url: url)
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset((1...20).flatMap(turn), isComplete: true)), previousStatus: "done")
        let model = ModelProbe()
        let (timeline, chat) = (runtime.timeline, runtime.chat)
        async let preview = index.activity(session: "s", timeline: timeline, chat: chat, scope: .preview,
                                           generate: true, policy: .always, summarize: model.generate)
        async let digest = index.activity(session: "s", timeline: timeline, chat: chat, scope: .digest,
                                          generate: true, policy: .always, summarize: model.generate)
        let summaries = await [preview.summary, digest.summary]
        #expect(summaries == ["Result 2", "Result 2"])
        #expect(await model.inputs.count == 2)
        let reopened = MessageIndex(url: url)
        let cached = await reopened.activity(session: "s", timeline: timeline, chat: chat,
            scope: .preview, generate: false, policy: .always)
        #expect(cached.summary == "Result 2")
        let disabled = await reopened.activity(session: "s", timeline: timeline, chat: chat,
            scope: .digest, generate: true, policy: .off, summarize: model.generate)
        #expect(disabled.summary == nil)
        runtime.apply(.conversation(.upsert([.init(id: "a20", content: .assistantText("Updated"))])), previousStatus: "done")
        let changed = await reopened.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
            scope: .digest, generate: true, policy: .always, summarize: model.generate)
        #expect(changed.summary == "Result 3")
        #expect(await model.inputs.last?.contains("Updated") == true)
    }
}

extension ActivityTests {
    @Test func catchUpDuringOpenTurnExcludesPreviouslySeenReply() async throws {
        let index = MessageIndex(url: nil)
        var runtime = RuntimeSession()
        for n in 1...2 {
            runtime.apply(.conversation(.upsert(turn(n))), previousStatus: "working")
            let conversation = try #require(runtime.chat.conversation)
            await index.markRead(session: "s", end: try #require(runtime.timeline.latest(conversation)))
        }
        runtime.apply(.conversation(.upsert(Array(turn(3).prefix(2)))), previousStatus: "working")
        let report = await index.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
                                          scope: .catchUp, generate: false)
        #expect(report.unseen == 0)
        #expect(report.exchanges.compactMap(\.request) == ["Request 3"])
    }

    @Test func failedEarlierSummaryCannotInflateCoverage() async {
        let index = MessageIndex(url: nil)
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset((1...5).flatMap(turn), isComplete: true)), previousStatus: "done")
        let report = await index.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
                                          scope: .catchUp, generate: true, policy: .always) { input in
            input.contains("Request 1") ? nil : "Only the final turn"
        }
        #expect(report.covered == 1)
        #expect(report.exchanges.count == 5)
        #expect(report.summary == "Only the final turn")
    }

    @Test func olderPagesCoverEveryRequestExactlyOnce() async {
        let index = MessageIndex(url: nil)
        var runtime = RuntimeSession()
        runtime.apply(.conversation(.reset((1...25).flatMap(turn), isComplete: true)), previousStatus: "done")
        var requests = [String]()
        for page in 0...3 {
            let report = await index.activity(session: "s", timeline: runtime.timeline, chat: runtime.chat,
                                              scope: .catchUp, generate: false, page: page)
            #expect(report.earlier == (page < 3))
            #expect(report.exchanges.compactMap(\.request).count <= 8)
            requests = report.exchanges.compactMap(\.request) + requests
        }
        #expect(requests == (1...25).map { "Request \($0)" })
    }
}
