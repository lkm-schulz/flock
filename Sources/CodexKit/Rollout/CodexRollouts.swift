import AgentKit
import Foundation

/// Messages of Codex threads, read without the app-server from the rollout files below `$CODEX_HOME/sessions` and, for threads
/// archived in Codex, `$CODEX_HOME/archived_sessions`.
///
/// Contract:
/// - `messages(of:)` returns the user prompts, replies, and plans of the current history of a thread, oldest first, with
///   the ids, text, and timestamps `thread/turns/list` reports. Attachments keep their position but no content.
///   Injected context, inter-agent messages, and items of other threads are left out.
/// - Reverts and forks: a rollout with a `history_base` continues another rollout, whose bytes after `end_byte_offset`
///   no longer belong to the history. `history_base.thread_id` is the last UUID in the file name of that rollout.
/// - Files are streamed: memory is bounded by the messages of one thread plus one record (`maxRecordBytes`).
/// - Errors are `Failure` or `CancellationError`. `Failure.isFinal` separates content this reader cannot use (no rollout,
///   missing or truncated base, undecodable first record) from files it could not access. No error quotes a record.
/// - An undecodable later record is skipped.
/// - File names are listed once, in `init`, which throws when a directory cannot be listed completely.
package struct CodexRollouts: Sendable {
    package struct Failure: LocalizedError {
        package let errorDescription: String?
        /// The same files give the same failure again; false for an I/O error.
        package let isFinal: Bool

        fileprivate init(_ description: String, isFinal: Bool = true) {
            errorDescription = "Codex rollout: " + description
            self.isFinal = isFinal
        }
    }

    package struct History: Sendable {
        package var items: [ConversationItem] = []
        /// Name of the newest rollout and its `history_mode`.
        package var file = ""
        package var mode: String?
        /// Names of the rollouts with a skipped record over `maxRecordBytes`, once per record.
        package var oversized: [String] = []

        package init() {}
    }

    /// Raised when the reader recognizes more, so that threads without messages are worth reading again.
    package static let version = 1

    private static let chunkBytes = 1 << 18
    /// Largest record of the rollouts checked for this limit: 6.6 MB. A longer record is skipped.
    private static let maxRecordBytes = 1 << 24
    private static let marker = Data(#""item_completed""#.utf8)
    private static let messageTypes = ["UserMessage", "AgentMessage", "Plan"].map { Data("\"\($0)\"".utf8) }

    /// Newest rollout by thread id; a revert starts a new file.
    private var latest: [String: URL] = [:]
    /// Rollout by the last UUID of its name: the thread id for the first file of a thread.
    private var files: [String: URL] = [:]

    package init(home: URL) throws {
        try list(home.appending(path: "sessions"))
        // Codex creates the directory when it archives the first thread. Listed last: a thread archived meanwhile is found.
        let archive = home.appending(path: "archived_sessions")
        if (try? FileManager.default.attributesOfItem(atPath: archive.path)) != nil { try list(archive) }
    }

    private mutating func list(_ directory: URL) throws {
        var failure: Failure?
        // The enumerator does not follow a symlink as its root.
        let paths = FileManager.default.enumerator(at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: nil) { url, error in
            failure = Failure("\(url.path): \(error.localizedDescription)", isFinal: false)
            return false
        }
        while let url = paths?.nextObject() as? URL {
            // rollout-<yyyy-MM-ddTHH-mm-ss>-<thread id>[_<file id>].jsonl
            guard url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("rollout-") else { continue }
            let ids = url.deletingPathExtension().lastPathComponent.dropFirst("rollout-yyyy-MM-ddTHH-mm-ss-".count).split(separator: "_")
            guard let thread = ids.first, let file = ids.last else { continue }
            files[String(file)] = url
            if let known = latest[String(thread)], known.lastPathComponent > url.lastPathComponent { continue }
            latest[String(thread)] = url
        }
        if let failure { throw failure }
    }

    @concurrent package func messages(of threadID: String) async throws -> History {
        var history = History()
        var positions: [String: Int] = [:]
        for segment in try segments(of: threadID) {
            history.file = segment.url.lastPathComponent
            history.mode = segment.mode
            let oversized = try Self.records(in: segment.url, end: segment.end) { line in
                guard line.range(of: Self.marker) != nil, Self.messageTypes.contains(where: { line.range(of: $0) != nil }),
                      let event = try? JSONDecoder().decode(Record<ItemCompleted>.self, from: line).payload,
                      event.type == "item_completed", event.thread_id == segment.threadID, let item = event.message else { return true }
                if let position = positions[item.id] {
                    history.items[position] = item
                } else {
                    positions[item.id] = history.items.count
                    history.items.append(item)
                }
                return true
            }
            history.oversized += Array(repeating: segment.url.lastPathComponent, count: oversized)
        }
        return history
    }

    private struct Segment {
        var url: URL
        var threadID: String
        var mode: String?
        /// Bytes that belong to the history; nil: the whole file.
        var end: Int?
    }

    private func segments(of threadID: String) throws -> [Segment] {
        guard var url = latest[threadID] else { throw Failure("not found") }
        var segments: [Segment] = []
        var end: Int?
        while true {
            guard !segments.contains(where: { $0.url == url }) else {
                throw Failure("circular history_base in \(url.lastPathComponent)")
            }
            var meta: SessionMeta?
            try Self.records(in: url, end: nil) { line in
                do { meta = try JSONDecoder().decode(Record<SessionMeta>.self, from: line).payload }
                catch { throw Failure("\(url.lastPathComponent): first record: \(Self.reason(error))") }
                return false
            }
            guard let meta else { throw Failure("\(url.lastPathComponent) has no complete record") }
            segments.append(Segment(url: url, threadID: meta.id, mode: meta.history_mode, end: end))
            guard let base = meta.history_base else { return segments.reversed() }
            guard let previous = files[base.thread_id] else {
                throw Failure("history_base of \(url.lastPathComponent) not found")
            }
            url = previous
            end = base.end_byte_offset
        }
    }

    /// Names the field, never its value: the debug description of a decoding error can quote the record.
    private static func reason(_ error: Error) -> String {
        func path(_ keys: [any CodingKey]) -> String { keys.map(\.stringValue).joined(separator: ".") }
        return switch error {
        case DecodingError.keyNotFound(let key, let context): "\(path(context.codingPath + [key])) not found"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context): "invalid \(path(context.codingPath))"
        default: "invalid JSON"
        }
    }

    private static func access<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch {
            // Cocoa reports a denied read as a failed save; the POSIX error is accurate.
            let cause = (error as NSError).underlyingErrors.first ?? error
            throw Failure("\(url.lastPathComponent): \(cause.localizedDescription)", isFinal: false)
        }
    }

    /// Calls `body` with each line of the first `end` bytes until `body` returns false. Returns the number of skipped records.
    @discardableResult
    private static func records(in url: URL, end: Int?, _ body: (Data) throws -> Bool) throws -> Int {
        let file = try access(url) { try FileHandle(forReadingFrom: url) }
        defer { try? file.close() }
        var remaining = end ?? .max
        var line = Data()
        var oversized = false
        var skipped = 0
        var reading = true
        while reading, remaining > 0 {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let chunk = try access(url, { try file.read(upToCount: min(chunkBytes, remaining)) }), !chunk.isEmpty else {
                    guard end == nil else { throw Failure("\(url.lastPathComponent) is truncated") }
                    reading = false
                    return
                }
                remaining -= chunk.count
                var rest = chunk[...]
                while reading, let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
                    if !oversized {
                        line.append(rest[..<newline])
                        reading = try body(line)
                    }
                    line.removeAll(keepingCapacity: line.count <= chunkBytes)
                    oversized = false
                    rest = rest[(newline + 1)...]
                }
                if !oversized { line.append(rest) }
                if line.count > maxRecordBytes {
                    line = Data()
                    oversized = true
                    skipped += 1
                }
            }
        }
        return skipped
    }
}

private struct Record<Payload: Decodable>: Decodable {
    var payload: Payload
}

private struct SessionMeta: Decodable {
    struct Base: Decodable {
        var thread_id: String
        var end_byte_offset: Int
    }

    var id: String
    var history_mode: String?
    var history_base: Base?
}

/// `event_msg` `item_completed`. Item types and content parts are named differently than in the app-server protocol.
private struct ItemCompleted: Decodable {
    struct Item: Decodable {
        var type: String
        var id: String
        var content: [Part]?
        var text: String?
    }

    struct Part: Decodable {
        var type: String
        var text: String?
    }

    var type: String
    var thread_id: String
    var item: Item
    var started_at_ms: Double?

    var message: ConversationItem? {
        let content = item.content ?? []
        let body: WireItem.Body
        switch item.type {
        case "UserMessage":
            body = .userMessage(clientID: nil, content: content.map { part in
                part.type == "text" ? .text(part.text ?? "") : .localImage(path: "")
            })
        case "AgentMessage":
            body = .agentMessage(text: content.compactMap(\.text).joined(), phase: nil, questions: nil)
        case "Plan":
            body = .plan(text: item.text ?? "")
        default: return nil
        }
        return ItemMapper.map(WireItem(id: item.id, body: body, startedAtMs: started_at_ms))
    }
}
