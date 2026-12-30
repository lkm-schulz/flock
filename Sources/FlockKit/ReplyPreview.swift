import AgentKit
import Foundation

extension Conversation {
    var replyPreview: String? {
        guard case let .turnEnded(end) = items.last?.content, end.outcome == .completed else { return nil }
        let turn = items.dropLast().reversed().prefix(while: \.isTurnContent)
        guard case let .reply(reply) = ConversationTurns.blocks(Array(turn.reversed()), isWorking: false).last else { return nil }
        let text = reply.compactMap(\.closingText).joined(separator: "\n\n")
        guard let markdown = try? AttributedString(markdown: String(text.prefix(4096))) else { return nil }

        // Foundation removes paragraph breaks between Markdown blocks.
        let blocks = markdown.runs[\.presentationIntent].map { _, range in String(markdown[range].characters) }
        let line = blocks.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > 240 ? String(line.prefix(239)) + "…" : line
    }
}
