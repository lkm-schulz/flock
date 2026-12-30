import Foundation

/// How long after its last output an agent still finds the conversation in the prompt cache of its provider. After
/// that, the next request reads the full context again.
///
/// An estimate: the providers don't report the state of the cache.
package struct PromptCacheLifetime: Sendable {
    /// Limits of a lifetime and of the idle time before a compaction, which only pays off within the lifetime.
    package static let minuteRange = 1...1_440
    private var stored: [Provider: Int] = [:]

    package init() {}

    /// Stored next to the settings of the idle compaction, which introduced the values.
    package static func current(in store: UserDefaults = IdleCompaction.preferences) -> Self {
        var lifetime = Self()
        for provider in Provider.agents {
            let minutes = store.integer(forKey: provider.rawValue + "MaxIdleMinutes")
            if minuteRange.contains(minutes) { lifetime.stored[provider] = minutes }
        }
        return lifetime
    }

    package func minutes(for provider: Provider) -> Int { stored[provider] ?? 55 }

    func duration(for provider: Provider) -> Duration { .seconds(minutes(for: provider) * 60) }
}
