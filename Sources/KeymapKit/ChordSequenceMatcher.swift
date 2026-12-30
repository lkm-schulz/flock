import Foundation

/// Matches key presses against key sequences of any length. Pure state machine, generic over what a sequence runs.
///
/// Contract:
/// - `handle` takes one key press, already converted to a `KeyChord`; chords are compared normalized.
/// - Idle or pending, the pressed chords so far plus the new one form the candidate.
///   A candidate that is a strict prefix of a bound sequence enters (or stays in) the pending state (`.pending`), even
///   when the candidate itself is bound; else a bound candidate returns `.matched`; else the result is `.cancelled`
///   when chords were pending (the caller swallows the key) and `.unmatched` when idle (the caller passes the key on).
///   `.matched` and `.cancelled` return to idle.
/// - With a `timeout`, a pending state older than `timeout` at the next press is dropped first, so that press starts
///   a new sequence. Without one, a pending state lasts until the next press.
/// - A sequence bound twice keeps the first binding.
/// - `reset()` returns to idle.
public struct ChordSequenceMatcher<Target: Sendable & Hashable>: Sendable {
    public enum Result: Sendable, Hashable {
        /// `sequence` is the bound sequence, as pressed.
        case matched(Target, sequence: [KeyChord])
        case pending
        case cancelled
        case unmatched
    }

    private let bound: [[KeyChord]: Target]
    private let prefixes: Set<[KeyChord]>
    public let timeout: Duration?
    public private(set) var pending: [KeyChord] = []
    private var pendingSince: ContinuousClock.Instant?

    public init(_ bindings: [(sequence: [KeyChord], target: Target)], timeout: Duration? = nil) {
        var bound: [[KeyChord]: Target] = [:]
        var prefixes: Set<[KeyChord]> = []
        for (sequence, target) in bindings where !sequence.isEmpty {
            let sequence = sequence.map(\.normalized)
            if bound[sequence] == nil { bound[sequence] = target }
            for length in 1..<sequence.count { prefixes.insert(Array(sequence.prefix(length))) }
        }
        self.bound = bound
        self.prefixes = prefixes
        self.timeout = timeout
    }

    public var isPending: Bool { !pending.isEmpty }

    /// Pending and not timed out at `now`: the next press continues the sequence.
    public func isPending(at now: ContinuousClock.Instant) -> Bool {
        guard let since = pendingSince else { return false }
        return timeout.map { now - since <= $0 } ?? true
    }

    /// `now`: time of the press; only read when `timeout` is set.
    public mutating func handle(_ chord: KeyChord, at now: ContinuousClock.Instant = .now) -> Result {
        if let timeout, let since = pendingSince, now - since > timeout { reset() }
        let wasPending = isPending
        let candidate = pending + [chord.normalized]
        if prefixes.contains(candidate) {
            pending = candidate
            pendingSince = now
            return .pending
        }
        reset()
        if let target = bound[candidate] { return .matched(target, sequence: candidate) }
        return wasPending ? .cancelled : .unmatched
    }

    public mutating func reset() {
        pending = []
        pendingSince = nil
    }
}
