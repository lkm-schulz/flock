import AgentKit
import Foundation

package struct IdleCompaction: Sendable {
    // The app and launch agent have separate standard defaults domains.
    package static var preferences: UserDefaults {
        UserDefaults(suiteName: FlockIPC.service + ".compaction")!
    }

    package enum Key {
        package static let enabled = "enabled"
        package static let minutes = "minutes"
        package static let absolute = "absolute"
        package static let percent = "percent"
        package static let tokens = "tokens"
    }

    package static let minuteRange = PromptCacheLifetime.minuteRange
    package var enabled = true
    package var minutes = 50
    package var absolute = true
    package var percent = 50
    package var tokens = 110_000

    package init() {}

    // App-only updates keep the previous manager, which assumes five minutes when the key is absent.
    package static func initializeDuration(in store: UserDefaults) {
        if store.object(forKey: Key.minutes) == nil {
            store.set(Self().minutes, forKey: Key.minutes)
        }
    }

    package enum Unit: Int {
        case whole = 1
        case thousands = 1_000

        package func display(_ value: Int) -> Decimal {
            Decimal(value) / Decimal(rawValue)
        }

        package func count(_ amount: Decimal, in range: ClosedRange<Int>) -> Int? {
            let scaled = amount * Decimal(rawValue)
            guard let count = NSDecimalNumber(decimal: scaled) as? Int,
                  Decimal(count) == scaled, range.contains(count) else { return nil }
            return count
        }
    }

    package static func current(in store: UserDefaults = preferences) -> Self {
        var policy = Self()
        policy.enabled = store.object(forKey: Key.enabled) as? Bool ?? policy.enabled
        policy.absolute = store.object(forKey: Key.absolute) as? Bool ?? policy.absolute
        policy.minutes = store.object(forKey: Key.minutes) as? Int ?? policy.minutes
        policy.percent = store.object(forKey: Key.percent) as? Int ?? policy.percent
        policy.tokens = store.object(forKey: Key.tokens) as? Int ?? policy.tokens
        return policy
    }

    func reached(_ details: SessionStatus?) -> Bool {
        guard enabled, Self.minuteRange.contains(minutes), let used = details?.contextTokens else { return false }
        if absolute { return tokens > 0 && used >= tokens }
        guard (1...100).contains(percent), let window = details?.contextWindowSize, window > 0 else { return false }
        return Double(used) * 100 >= Double(window) * Double(percent)
    }
}

extension FlockUpdate.Chat {
    var idleForCompaction: Bool {
        (status == "idle" || status == "done") && requests.isEmpty && cards?.isEmpty != false
            && conversation?.compacting == nil && conversation?.queuedPrompts.isEmpty != false
            && conversation?.subagents.allSatisfy(\.isFinished) != false
    }
}

extension AgentRuntime {
    // Provider RPCs can outlive cancellation. Bound the time the engine holds the send reservation.
    func requestIdleCompaction(by deadline: ContinuousClock.Instant) async throws -> Bool {
        do {
            return try await within(.seconds(10), orThrow: "The agent didn't acknowledge compaction within 10 seconds.") {
                try await compactWhileIdle(by: deadline)
            }
        } catch is CancellationError where Task.isCancelled { return false }
    }
}
