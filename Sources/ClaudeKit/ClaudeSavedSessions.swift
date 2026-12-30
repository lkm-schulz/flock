import AgentKit
import FileStoreKit
import Foundation
import HerdrKit

/// `SavedSessionSource` over Claude Code transcripts. The transcript never states the context window.
package struct ClaudeSavedSessions: SavedSessionSource {
    private let locate: @Sendable (String) -> URL?

    /// `locate` returns the transcript of a session ID, nil when no file exists.
    package init(locate: @escaping @Sendable (String) -> URL?) { self.locate = locate }

    private func ends(_ id: String) throws -> FileEnds {
        guard let file = locate(id) else { throw SavedSessionError.missing }
        return try FileEnds(file, head: SavedSessionLimits.head, tail: SavedSessionLimits.tail)
    }

    package func read(_ ids: Set<String>) -> [String: Result<SavedSession, any Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, Result {
                let file = try ends(id)
                let context = TranscriptContext.latest(in: file.tail)
                return SavedSession(
                    started: Self.started(in: file.head), updated: Self.updated(in: file.tail), bytes: file.size,
                    model: context.map { ClaudeSettings.modelName(of: $0.model) },
                    context: .init(tokens: context?.tokens, model: context?.model, date: context?.date, cacheExpiry: context?.cacheExpiry)
                )
            })
        })
    }

    package func lastExchange(_ id: String) throws -> SavedExchange? {
        let file = try ends(id)
        let lines = file.isWhole ? file.tail.split(separator: UInt8(ascii: "\n")).map { Data($0) } : TranscriptTail.cut(file.tail).lines
        let transcript = Transcript(lines: TranscriptTail.parse(lines, includeSidechains: false))
        if let exchange = SavedExchange(ClaudeConversation.items(transcript.entries)) { return exchange }
        guard file.isWhole else { throw SavedSessionError.messageNotFound }
        return nil
    }

    /// First timestamp; the records before it carry none.
    private static func started(in head: Data) -> Date? {
        var rest = head
        while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
            if let date = date(of: try? JSONValue.parse(Data(rest[..<end]))) { return date }
            rest = rest[(end + 1)...]
        }
        return nil
    }

    /// Last prompt, reply, or tool result of the main conversation. Other records also follow from housekeeping.
    private static func updated(in tail: Data) -> Date? {
        let key = Data(#""timestamp""#.utf8)
        for line in LinesFromEnd(tail) where line.range(of: key) != nil {
            guard let entry = try? JSONValue.parse(Data(line)), entry["isSidechain"]?.boolValue != true,
                  ["user", "assistant"].contains(entry["type"]?.stringValue), let date = date(of: entry) else { continue }
            return date
        }
        return nil
    }

    private static func date(of entry: JSONValue?) -> Date? {
        entry?["timestamp"]?.stringValue.flatMap(TranscriptParser.parseDate)
    }
}
