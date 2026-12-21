import AgentKit
import FileStoreKit
import Foundation
import HerdrKit
import PerfKit

/// A `PreCompact` or `PostCompact` hook run, from `hooks/herdr-view-event.py` (`events/<session>.jsonl`).
public enum CompactionEvent: Sendable, Hashable {
    case started(trigger: CompactionTrigger?, at: Date)
    case finished(trigger: CompactionTrigger?, at: Date)
}

/// Compaction hook events of one session.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `events(for:)` returns a new stream per call. It yields every recorded event in file order, history first, then
///   events appended later, batched per read. `CompactionState` drops history that no longer applies.
/// - A missing event file is not an error (the event hook may not be installed); the stream stays silent.
/// - The stream never fails; it runs until the consumer cancels.
public protocol CompactionSource: Sendable {
    func events(for session: ClaudeSessionID) -> AsyncStream<[CompactionEvent]>
}

/// The compaction a session runs, if any.
///
/// Starts with a `started` event. Ends with the first of: `finished` event, compact boundary in the transcript at or
/// after the start, agent no longer working (after it was seen working, or once `idleGrace` passed since the start),
/// `timeout` since the start.
/// Claude Code writes neither `PostCompact` nor a transcript record when the user cancels a compaction with Esc
/// (verified with Claude Code 2.1.326), so the agent status is the only end signal of a cancelled compaction.
/// Pure value type; callers pass the clock. `update` must also run on a timer while `current` is set.
public struct CompactionState: Sendable, Hashable {
    public struct Compaction: Sendable, Hashable {
        public var trigger: CompactionTrigger?
        public var startedAt: Date
    }

    /// Seconds after which a compaction counts as ended without any end signal.
    public static let defaultTimeout: TimeInterval = 600
    /// Seconds a compaction may run before Herdr reports the agent working; Herdr lags the `PreCompact` hook.
    public static let defaultIdleGrace: TimeInterval = 5

    public private(set) var current: Compaction?
    public var timeout: TimeInterval
    public var idleGrace: TimeInterval
    private var sawWorking = false

    public var isActive: Bool { current != nil }

    public init(timeout: TimeInterval = defaultTimeout, idleGrace: TimeInterval = defaultIdleGrace) {
        self.timeout = timeout
        self.idleGrace = idleGrace
    }

    public mutating func apply(_ events: [CompactionEvent]) {
        for event in events {
            switch event {
            case let .started(trigger, at):
                current = Compaction(trigger: trigger, startedAt: at)
                sawWorking = false
            case let .finished(_, at):
                if let current, at >= current.startedAt { end() }
            }
        }
    }

    /// Ends the compaction once the transcript holds a compact boundary written at or after its start.
    public mutating func prune(against entries: [TranscriptEntry]) {
        guard let current else { return }
        // Searched from the end: the boundary is among the newest entries.
        let landed = entries.reversed().contains { entry in
            guard case .compactBoundary = entry.content, let time = entry.timestamp else { return false }
            return time >= current.startedAt
        }
        if landed { end() }
    }

    /// Feeds the Herdr agent status and the clock; ends a cancelled, abandoned or timed-out compaction.
    public mutating func update(agentWorking: Bool, now: Date = Date()) {
        guard let current else { return }
        let age = now.timeIntervalSince(current.startedAt)
        if agentWorking {
            sawWorking = true
            if age > timeout { end() }
        } else if sawWorking || age > idleGrace {
            end()
        }
    }

    private mutating func end() {
        current = nil
        sawWorking = false
    }
}

/// `CompactionSource` polling `<bridge>/events/<session>.jsonl`: reads at most every `pollInterval` and between reads
/// waits for a change of the file (`FileChangeSignal`), at most `idleInterval`.
/// The event hook truncates the file at a compaction start once it exceeds 64 KiB; reading then restarts at the first
/// byte (`FileFollower`).
public struct FileCompactionSource: CompactionSource {
    public let directory: URL
    public let pollInterval: Duration
    public let idleInterval: Duration

    public init(
        directory: URL = BridgeDirectory.url.appending(path: "events"), pollInterval: Duration = .milliseconds(250),
        idleInterval: Duration = .seconds(5)
    ) {
        self.directory = directory
        self.pollInterval = pollInterval
        self.idleInterval = idleInterval
    }

    public func events(for session: ClaudeSessionID) -> AsyncStream<[CompactionEvent]> {
        let path = directory.appending(path: "\(session.rawValue).jsonl")
        let interval = pollInterval, idleInterval = idleInterval
        return AsyncStream { continuation in
            let task = Task {
                let signal = FileChangeSignal(url: path)
                var follower = FileFollower()
                while !Task.isCancelled {
                    // Read errors leave the stream silent until the file is readable again (contract: never fails).
                    let events = ((try? follower.newLines(path)) ?? nil ?? []).compactMap(Self.decode)
                    Perf.event(events.isEmpty ? "compaction.poll.idle" : "compaction.poll.work", .live, units: events.count)
                    if !events.isEmpty { continuation.yield(events) }
                    try? await Task.sleep(for: interval)
                    await signal.wait(upTo: idleInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Decodes one event file line `{"event","trigger","ts"}`; nil for other events and malformed lines.
    public static func decode(_ line: Data) -> CompactionEvent? {
        guard let record = try? JSONValue.parse(line), let ts = record["ts"]?.doubleValue else { return nil }
        let trigger = record["trigger"]?.stringValue.flatMap(CompactionTrigger.init(rawValue:))
        let time = Date(timeIntervalSince1970: ts)
        switch record["event"]?.stringValue {
        case "PreCompact": return .started(trigger: trigger, at: time)
        case "PostCompact": return .finished(trigger: trigger, at: time)
        default: return nil
        }
    }
}
