import AgentKit
@testable import FlockKit
import Foundation
import Testing

struct SessionPreviewTests {
    @Test func restoresOnlyMatchingLegacyPromptTitles() {
        let prompt = "Task: Stop when invoked** resolve pending requests before exit"
        var session = Catalog.Session(id: "test", name: "Task: Stop when invoked** resolve…", directory: nil,
                                      provider: "codex", terminalID: "", status: "done")
        let chat = Conversation(items: [.init(id: "1", content: .userPrompt(.init(parts: [.typed(prompt)])))])
        session.generatedTitle = session.name
        #expect(session.restoredPromptTitle(in: chat) == prompt)
        #expect(session.restoredPromptTitle(in: Conversation(items: chat.items, isComplete: false)) == nil)
        #expect(session.restoredPromptTitle(in: Conversation(items: [
            .init(id: "2", content: .userPrompt(.init(parts: [.typed("Another long prompt about a different subject")])))
        ])) == nil)
        session.nameSource = .renamed
        #expect(session.restoredPromptTitle(in: chat) == nil)
        session.nameSource = nil
        session.generatedTitle = nil
        #expect(session.restoredPromptTitle(in: chat) == nil)
    }

    @Test func powerPolicies() {
        for low in [false, true] {
            #expect(!LocalGeneration.off.allows(lowPower: low))
            #expect(LocalGeneration.automatic.allows(lowPower: low) == !low)
            #expect(LocalGeneration.always.allows(lowPower: low))
        }
    }

    @Test func latestTurnOnly() throws {
        var chat = FlockUpdate.Chat()
        chat.conversation = Conversation(items: [
            .init(id: "previous", content: .assistantText("Already done")),
            .init(id: "new", content: .userPrompt(.init(parts: [.typed("Check\n  again")]))),
        ])
        let preview = SessionPreview(chat: chat)
        #expect(preview.request == "Check\n  again")
        #expect(preview.update == nil)
        chat.receive(.conversation(.upsert([
            .init(id: "latest", content: .assistantText("Test " + String(repeating: "🐦", count: 3000)))
        ])))
        let update = try #require(SessionPreview(chat: chat).update)
        #expect(update.hasSuffix("🐦…"))
        #expect(update.utf8.count <= 1803)
    }

    @Test func previewAndCatchUpKeepParagraphs() {
        let reply = "\n**Goal**\r\nFix previews.\r\n  \r\n\n\n**Progress**\n  - Built Flock.\n\n"
        let expected = "**Goal**\nFix previews.\n\n**Progress**\n  - Built Flock."
        let item = ConversationItem(id: "reply", content: .assistantText(reply))
        var chat = FlockUpdate.Chat()
        chat.conversation = Conversation(items: [item])
        #expect(SessionPreview(chat: chat).update == expected)
        var turn = ActivityTurn()
        turn.append(item)
        #expect(turn.update == expected)
        #expect(SessionPreview.excerpt(reply, bytes: 600) == "**Goal** Fix previews. **Progress** - Built Flock.")
    }

    @Test func blockerComesFromLiveRequests() {
        var chat = FlockUpdate.Chat()
        chat.receive(.message(role: "assistant", text: "Do you agree?"))
        let card = AgentRequest(id: "approval", session: .init(kind: .codex, value: "s"), created: Date(),
                                kind: .questions([Question(id: "q", question: "Deploy?")]), blocksTurn: false)
        chat.receive(.cards([card]))
        #expect(SessionPreview(chat: chat).blocking == nil)
        chat.receive(.request(id: "test", prompt: "Run tests?", choices: [], allowsText: true))
        #expect(SessionPreview(chat: chat).blocking == "Run tests?")
        chat.receive(.resolved("test"))
        #expect(SessionPreview(chat: chat).blocking == nil)
    }
}

extension SessionPreviewTests {
    @Test func titlesNeedASustainedTopicChange() throws {
        func change(_ prompts: [String]) -> SessionTitleGenerator.TopicChange? {
            let items = prompts.enumerated().flatMap { n, text in
                [ConversationItem(id: "q\(n)", content: .userPrompt(.init(parts: [.typed(text)]))),
                 ConversationItem(id: "e\(n)", content: .turnEnded(.init()))]
            }
            let conversation = Conversation(items: items)
            var timeline = ActivityTimeline()
            timeline.record(.reset(items, isComplete: true), conversation: conversation)
            return SessionTitleGenerator.TopicChange(title: "Fix sidebar resizing", conversation: conversation, timeline: timeline)
        }
        let initial = "Fix the sidebar resizing issue"
        let next = "Implement telemetry sampling for successful requests"
        #expect(change([initial, next]) == nil)
        #expect(change([initial, next, "Please also fix sidebar sampling"]) == nil)
        #expect(change([initial, "Add more tests please", "Please check the tests"]) == nil)
        let candidate = try #require(change([initial, next, "Measure telemetry sampling overhead"]))
        #expect(candidate.accepts("Reduce telemetry overhead"))
        #expect(!candidate.accepts("Improve documentation"))
    }
}
