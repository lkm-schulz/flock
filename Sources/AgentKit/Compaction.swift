import Foundation

/// What started a compaction: the user (`/compact`), or the agent on its own (context window full, idle compaction).
public enum CompactionTrigger: String, Sendable, Hashable, Codable {
    case manual
    case auto
}
