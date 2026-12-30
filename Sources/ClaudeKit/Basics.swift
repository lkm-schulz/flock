import Foundation
import HerdrKit

/// Claude Code session UUID (`session_id` in hooks and statusline JSON).
public struct ClaudeSessionID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Permission mode of a Claude Code session (hook `permission_mode`, transcript `permission-mode` records).
public enum PermissionMode: String, Sendable, Hashable, Codable, CaseIterable {
    case `default`, plan, acceptEdits, auto, dontAsk, bypassPermissions
}

/// Reasoning effort (`/effort <level>`).
public enum Effort: String, Sendable, Hashable, Codable, CaseIterable {
    case low, medium, high, xhigh, max, auto
}

/// Failure of a ClaudeKit operation. Every case carries the text shown to the user.
public enum ClaudeError: Error, Sendable, Hashable, LocalizedError {
    /// A file could not be read or written; `path` names it.
    case io(path: String, reason: String)
    /// The response does not fit the request kind (e.g. answers for a permission request).
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot access \(path): \(reason)"
        case let .invalidResponse(detail): "Invalid response: \(detail)"
        }
    }
}
