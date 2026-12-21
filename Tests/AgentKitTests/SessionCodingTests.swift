import AgentKit
import Foundation
import Testing

struct SessionCodingTests {
    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
    }

    @Test func decodedConversationAcceptsStreamingUpdates() throws {
        let prompt = UserPrompt(
            parts: [.typed("Describe"), .pasted("the image")],
            images: [.init(mediaType: "image/png", data: Data([0, 255]))], clientID: "local",
            questionReplies: [.init(questionID: "q", question: "Where?", answer: "Here")]
        )
        var conversation = Conversation(items: [
            .init(id: "p", content: .userPrompt(prompt)),
            .init(id: "a", content: .assistantText("A"), isProvisional: true, isFinalAnswer: true),
        ], isComplete: false)
        conversation.apply([
            .title("Example"),
            .queuedPrompts([.init(id: "queued", text: "Next", clientID: "local", fileCount: 1)]),
            .subagents([.init(id: "s", entryID: "p", description: "Describe", state: .running)]),
            .backgroundShells([.init(id: "b", entryID: "p", title: "Build")]),
        ])

        var restored = try roundTrip(conversation)
        #expect(restored == conversation)
        let delta = ConversationUpdate.appendText(itemID: "a", part: .assistantText, text: " cat")
        restored.apply(try roundTrip(delta))
        #expect(restored.items.last?.content == .assistantText("A cat"))
    }

    @Test func requestsRetainAnswerConstraintsAndIdentity() throws {
        var request = AgentRequest(
            id: "request", session: .init(kind: .codex, value: "thread"), created: Date(),
            kind: .questions([.init(
                id: "q", question: "Which?", options: [.init(label: "A"), .init(label: "B")],
                multiSelect: true, allowsOther: false
            )]), itemID: "tool", showsItem: true
        )
        request.requiresExplicitAnswer = true
        let response = RequestResponse.answer(["q": ["A", "B"]])
        #expect(try roundTrip(request) == request)
        #expect(try roundTrip(response) == response)
    }

    @Test func statusAndPromptKeepAgentValues() throws {
        var status = SessionStatus(settings: [.init(id: .effort, label: "Effort", current: "high")])
        status.idleSince = Date()
        status.phase = .waitingForBackgroundAgents(2)
        status.git = GitStatus(branch: "main", hasStaged: true)
        let prompt = PromptSubmission(text: "Check", files: [URL(fileURLWithPath: "/tmp/a b.png")])
        let capabilities: AgentCapabilities = [.steer, .imagesInPrompt]
        #expect(try roundTrip(status) == status)
        #expect(try roundTrip(prompt) == prompt)
        #expect(!capabilities.contains(.sendNow))
        #expect(try roundTrip(capabilities) == capabilities)
    }
}
