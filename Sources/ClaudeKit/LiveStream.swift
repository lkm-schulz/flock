import FileStoreKit
import Foundation
import HerdrKit
import PerfKit

/// A chunk of assistant text while it streams, from `hooks/herdr-view-stream.py` (`stream/<session>.jsonl`).
public struct LiveDelta: Sendable, Hashable {
    /// Streaming message ID; it does not appear in the transcript (neither does the hook `turn_id`).
    public var messageID: String
    /// Position of the delta in its message; nil in lines without `index`, which count in arrival order.
    public var index: Int?
    public var text: String
    /// Last delta of the message.
    public var isFinal: Bool
    /// When the hook wrote the delta (`ts`); nil in lines written before the field existed.
    public var timestamp: Date?

    public init(messageID: String, index: Int? = nil, text: String, isFinal: Bool = false, timestamp: Date? = nil) {
        self.messageID = messageID
        self.index = index
        self.text = text
        self.isFinal = isFinal
        self.timestamp = timestamp
    }
}

/// Streaming assistant text for one session, ahead of the transcript.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `deltas(for:)` returns a new stream per call. It yields deltas appended after the call, in order, batched per
///   read. History from before the call is replayed only for messages not yet final whose last delta is younger than
///   `LiveMessages.defaultIdleTimeout`.
/// - A missing stream file is not an error (the stream hook may not be installed); the stream stays silent.
/// - The stream never fails; it runs until the consumer cancels.
public protocol LiveStreamSource: Sendable {
    func deltas(for session: ClaudeSessionID) -> AsyncStream<[LiveDelta]>
}

/// Assistant text that is still streaming.
public struct LiveMessage: Identifiable, Sendable, Hashable {
    public let id: String
    /// Deltas received so far, joined in `index` order.
    public var text: String { chunks.sorted { $0.key < $1.key }.map(\.value).joined() }
    public var finishedAt: Date?
    /// Time of the latest delta.
    public var updatedAt: Date
    private var chunks: [Int: String] = [:]

    public init(id: String, text: String, finishedAt: Date? = nil, updatedAt: Date = Date()) {
        self.id = id
        self.finishedAt = finishedAt
        self.updatedAt = updatedAt
        add(text, at: nil)
    }

    /// Adds `text` at `index`; a nil index appends after every chunk so far.
    mutating func add(_ text: String, at index: Int?) {
        let position = index ?? ((chunks.keys.max() ?? -1) + 1)
        chunks[position, default: ""] += text
    }
}

/// Live messages of one session (ported from the proof of concept `StreamTail`).
/// A message is shown until the transcript holds the same text, matched by text because no streaming ID reaches the
/// transcript (verified with Claude Code 2.1.326: `message_id` and `turn_id` appear in no transcript record).
/// The transcript record can land before the last deltas of its message (observed: entry and turn end written before
/// both deltas), so `apply` also matches against the texts of the latest `prune`.
/// A message without final delta (stream interrupted) ends with the turn or after `idleTimeout` without deltas.
/// Deltas join in `index` order: the hook runs once per batch and batches of one message can arrive out of order.
/// A delta of a message already pruned is ignored.
/// Pure value type; callers pass the clock. `expire` must also run on a timer: it is the only removal while neither
/// deltas nor transcript records arrive.
public struct LiveMessages: Sendable, Hashable {
    public static let defaultIdleTimeout: TimeInterval = 120

    public private(set) var messages: [LiveMessage] = []
    /// IDs of recently pruned messages, oldest first, bounded by `closedLimit`.
    private var closed: [String] = []
    private static let closedLimit = 64
    /// Normalized assistant texts of the entries passed to the latest `prune`.
    private var landed: Set<String> = []
    /// Seconds a finished message stays without a transcript match before it is dropped.
    public var unmatchedTimeout: TimeInterval
    /// Seconds an unfinished message stays without a new delta before it is dropped.
    public var idleTimeout: TimeInterval

    public init(unmatchedTimeout: TimeInterval = 20, idleTimeout: TimeInterval = defaultIdleTimeout) {
        self.unmatchedTimeout = unmatchedTimeout
        self.idleTimeout = idleTimeout
    }

    /// Appends `deltas`; a delta without `timestamp` counts as written at `now`.
    public mutating func apply(_ deltas: [LiveDelta], now: Date = Date()) {
        for delta in deltas where !closed.contains(delta.messageID) {
            let time = delta.timestamp ?? now
            if let index = messages.firstIndex(where: { $0.id == delta.messageID }) {
                messages[index].add(delta.text, at: delta.index)
                messages[index].updatedAt = max(messages[index].updatedAt, time)
                if delta.isFinal { messages[index].finishedAt = now }
            } else {
                var message = LiveMessage(id: delta.messageID, text: "", finishedAt: delta.isFinal ? now : nil, updatedAt: time)
                message.add(delta.text, at: delta.index)
                messages.append(message)
            }
        }
        close(messages.filter { landed.contains(Self.normalize($0.text)) }.map(\.id))
    }

    /// Drops messages whose text landed in the transcript (compared against the last 50 entries) and messages whose
    /// latest delta precedes the latest turn end or interruption.
    public mutating func prune(against entries: [TranscriptEntry]) {
        // Recorded without live messages too: the deltas of a landed message can still follow.
        let recent = entries.suffix(50)
        landed = Set(recent.compactMap { entry -> String? in
            if case let .assistantText(text) = entry.content { return Self.normalize(text) }
            return nil
        })
        guard !messages.isEmpty else { return }
        let turnEnd = recent.last { entry in
            guard entry.timestamp != nil else { return false }
            switch entry.content {
            case .turnEnded: return true
            case let .notice(notice): return notice.kind == .interrupted
            default: return false
            }
        }?.timestamp
        close(messages.filter { message in
            landed.contains(Self.normalize(message.text)) || turnEnd.map { message.updatedAt <= $0 } ?? false
        }.map(\.id))
    }

    /// Removes the messages `pruned` and ignores their later deltas.
    private mutating func close(_ pruned: [String]) {
        guard !pruned.isEmpty else { return }
        messages.removeAll { pruned.contains($0.id) }
        closed = Array((closed + pruned).suffix(Self.closedLimit))
    }

    /// Drops finished messages older than `unmatchedTimeout` and unfinished messages idle longer than `idleTimeout`.
    public mutating func expire(now: Date = Date()) {
        messages.removeAll { message in
            if let finishedAt = message.finishedAt { return now.timeIntervalSince(finishedAt) > unmatchedTimeout }
            return now.timeIntervalSince(message.updatedAt) > idleTimeout
        }
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// `LiveStreamSource` polling `<bridge>/stream/<session>.jsonl`: reads at most every `pollInterval` and between reads
/// waits for a change of the file (`FileChangeSignal`), at most `idleInterval`.
/// The stream hook truncates the file at the start of a message once it exceeds 1 MiB; reading then restarts at the
/// first byte (`FileFollower`), which holds only the new message.
public struct FileLiveStreamSource: LiveStreamSource {
    public let directory: URL
    public let pollInterval: Duration
    public let idleInterval: Duration

    public init(
        directory: URL = BridgeDirectory.url.appending(path: "stream"), pollInterval: Duration = .milliseconds(150),
        idleInterval: Duration = .seconds(5)
    ) {
        self.directory = directory
        self.pollInterval = pollInterval
        self.idleInterval = idleInterval
    }

    public func deltas(for session: ClaudeSessionID) -> AsyncStream<[LiveDelta]> {
        let path = directory.appending(path: "\(session.rawValue).jsonl")
        let interval = pollInterval, idleInterval = idleInterval
        return AsyncStream { continuation in
            let task = Task {
                let signal = FileChangeSignal(url: path)
                var follower = FileFollower()
                var initial = true
                while !Task.isCancelled {
                    // Read errors leave the stream silent until the file is readable again (contract: never fails).
                    var deltas = ((try? follower.newLines(path)) ?? nil ?? []).compactMap(Self.decode)
                    if initial {
                        deltas = Self.openMessages(deltas, file: path)
                        initial = false
                    }
                    Perf.event(deltas.isEmpty ? "live.poll.idle" : "live.poll.work", .live, units: deltas.count)
                    if !deltas.isEmpty { continuation.yield(deltas) }
                    try? await Task.sleep(for: interval)
                    await signal.wait(upTo: idleInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// History before the call: messages without final delta whose last delta is recent. Lines without `ts` date
    /// from the file modification time.
    static func openMessages(_ deltas: [LiveDelta], file: URL, now: Date = Date()) -> [LiveDelta] {
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
        var lastUpdate: [String: Date] = [:]
        var finished: Set<String> = []
        for delta in deltas {
            lastUpdate[delta.messageID] = delta.timestamp ?? modified
            if delta.isFinal { finished.insert(delta.messageID) }
        }
        let open = Set(lastUpdate.filter { id, time in
            !finished.contains(id) && now.timeIntervalSince(time) <= LiveMessages.defaultIdleTimeout
        }.keys)
        return deltas.filter { open.contains($0.messageID) }
    }

    /// Decodes one stream file line `{"message_id","index","final","delta","ts"?}`.
    public static func decode(_ line: Data) -> LiveDelta? {
        guard let record = try? JSONValue.parse(line),
              let id = record["message_id"]?.stringValue,
              let delta = record["delta"]?.stringValue else { return nil }
        return LiveDelta(
            messageID: id, index: record["index"]?.intValue, text: delta, isFinal: record["final"]?.boolValue ?? false,
            timestamp: record["ts"]?.doubleValue.map(Date.init(timeIntervalSince1970:))
        )
    }
}
