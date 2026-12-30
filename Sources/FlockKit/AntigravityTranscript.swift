import AgentKit
import Foundation
import HerdrKit

struct AntigravityTranscript {
    private var history = Conversation()
    private var current: ConversationItem?
    private var tools: [String: ToolUse] = [:]

    mutating func finishReplay(emit: (AgentEvent) -> Void) {
        current = nil
        for (id, var tool) in tools where tool.status == .running {
            tool.status = .interrupted
            history.apply(.upsert([.init(id: id, content: .tool(tool))]))
        }
        tools.removeAll()
        emit(.conversation(.reset(history.items, isComplete: true)))
        history = Conversation()
    }

    mutating func prompt(_ prompt: UserPrompt, emit: (AgentEvent) -> Void) {
        finishText(emit: emit)
        emit(.conversation(.upsert([.init(id: UUID().uuidString, timestamp: Date(), content: .userPrompt(prompt))])))
    }

    mutating func finishTurn(interrupted: Bool, duration: Int?, emit: (AgentEvent) -> Void) {
        finishText(emit: emit)
        for (id, var tool) in tools where tool.status == .running {
            tool.status = interrupted ? .interrupted : .completed
            emit(.conversation(.upsert([.init(id: id, content: .tool(tool))])))
        }
        tools.removeAll()
        let end = TurnEnd(outcome: interrupted ? .interrupted : .completed, durationMilliseconds: duration)
        emit(.conversation(.upsert([.init(id: UUID().uuidString, timestamp: Date(), content: .turnEnded(end))])))
    }

    func tool(_ data: JSONValue) -> ToolUse {
        let previous = data["toolCallId"]?.stringValue.flatMap { tools[$0] }
        return AntigravityTool.map(data, previous: previous)
    }

    mutating func consume(_ data: JSONValue, loading: Bool, emit: (AgentEvent) -> Void) {
        let type = data["sessionUpdate"]?.stringValue
        let content: ConversationItem.Content
        switch type {
        case "user_message_chunk" where loading:
            guard let block = data["content"] else { return }
            var prompt = UserPrompt(parts: [])
            if case .userPrompt(let previous) = current?.content { prompt = previous }
            else { current = nil }
            if let text = block["text"]?.stringValue {
                prompt.parts = [.typed(prompt.text + text)]
            } else if block["type"] == "audio" {
                let index = prompt.images.count + (prompt.audio?.count ?? 0)
                prompt.audio = (prompt.audio ?? []) + [.init(path: nil, index: index)]
            } else if let mime = block["mimeType"]?.stringValue, mime.hasPrefix("image/"),
                      let data = block["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }) {
                prompt.images.append(.init(mediaType: mime, data: data))
            } else { return }
            content = .userPrompt(prompt)
        case "agent_message_chunk", "agent_thought_chunk":
            guard let text = data["content"]?["text"]?.stringValue, !text.isEmpty else { return }
            switch (type, current?.content) {
            case ("agent_message_chunk", .assistantText(let prior)): content = .assistantText(prior + text)
            case ("agent_thought_chunk", .reasoning(let prior)): content = .reasoning(.init(text: prior.text + text))
            default:
                finishText(emit: emit)
                content = type == "agent_message_chunk" ? .assistantText(text) : .reasoning(.init(text: text))
            }
        case "tool_call", "tool_call_update":
            finishText(emit: emit)
            let call = tool(data)
            tools[call.id] = call
            publish(.init(id: call.id, content: .tool(call)), loading: loading, emit: emit)
            return
        default: return
        }
        let item = ConversationItem(
            id: current?.id ?? UUID().uuidString, timestamp: loading ? nil : current?.timestamp ?? Date(),
            content: content, isProvisional: !loading && type == "agent_message_chunk"
        )
        current = item
        publish(item, loading: loading, emit: emit)
    }

    private mutating func publish(_ item: ConversationItem, loading: Bool, emit: (AgentEvent) -> Void) {
        if loading { history.apply(.upsert([item])) }
        else { emit(.conversation(.upsert([item]))) }
    }

    private mutating func finishText(emit: (AgentEvent) -> Void) {
        defer { current = nil }
        guard var item = current, item.isProvisional else { return }
        item.isProvisional = false
        emit(.conversation(.upsert([item])))
    }
}
