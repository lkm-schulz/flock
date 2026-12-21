import Foundation
import HerdrKit

/// Claude Code session UUID (`session_id` in hooks and statusline JSON, `agent_session.value` in Herdr).
/// `/clear` and `/resume` start a new session ID in the same pane.
public struct ClaudeSessionID: HerdrIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public extension Agent {
    /// Claude Code session of this agent, when Herdr reports one.
    var claudeSession: ClaudeSessionID? {
        guard let session, session.agent == "claude" else { return nil }
        return session.sessionID.map(ClaudeSessionID.init(rawValue:))
    }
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
    /// A file was read but its content is invalid; `path` names it.
    case invalidFile(path: String, reason: String)
    /// A hook request was already answered or released, or its hook exited.
    case requestGone(id: String)
    /// The response does not fit the request kind (e.g. answers for a permission request).
    case invalidResponse(String)
    /// The permission mode was not reached after cycling through every mode.
    case permissionModeUnreachable(PermissionMode)
    /// The pane footer shows no permission mode (a dialog is open, or the pane is no Claude Code prompt), so Shift+Tab
    /// is not sent: in a dialog it would act on the dialog.
    case permissionModeUnreadable
    /// The operation needs the Claude session ID, which Herdr does not report for this pane.
    case sessionUnknown
    /// The Claude Code prompt input still shows text after clearing, or stopped showing.
    case inputNotCleared
    /// Placeholder implementation; the named component is not built yet.
    case notImplemented(String)
    /// The Claude Code agent panel of the pane did not respond as expected; the message says what failed.
    case agentPanel(String)
    /// A message reached the subagent, but the pane still shows the transcript of the subagent, so the next prompt
    /// would go to the subagent too.
    case subagentViewStuck

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot access \(path): \(reason)"
        case let .invalidFile(path, reason): "Invalid \(path): \(reason)"
        case let .requestGone(id): "Request \(id) was already answered or withdrawn"
        case let .invalidResponse(detail): "Invalid response: \(detail)"
        case let .permissionModeUnreachable(mode): "Permission mode \(mode.rawValue) not reachable with Shift+Tab"
        case .permissionModeUnreadable: "The Claude Code footer shows no permission mode; close open dialogs first"
        case .sessionUnknown: "Herdr reports no Claude session for this pane"
        case .inputNotCleared: "Couldn't empty the Claude Code input; the Terminal view shows what remains"
        case let .notImplemented(detail): "Not implemented yet: \(detail)"
        case let .agentPanel(detail): detail
        case .subagentViewStuck:
            "The message reached the subagent, but Claude Code still shows its transcript. Select main below the prompt in the Terminal view before sending another prompt."
        }
    }
}

/// Directory shared with the hook scripts in `hooks/`: `$HERDR_VIEW_DIR`, default
/// `~/Library/Application Support/HerdrView` (`defaultURL`, the default of the hooks). The hooks read the same
/// variable, so a test session and an app started with it set use a separate bridge.
/// Layout: `alive` (heartbeat), `requests/`, `responses/`, `stream/<session>.jsonl`, `status/<session>.json`.
public enum BridgeDirectory {
    public static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/HerdrView", directoryHint: .isDirectory)

    public static var url: URL { url(fallback: defaultURL) }

    /// `$HERDR_VIEW_DIR` when set and non-empty, else `fallback`. A dev build passes its own directory as `fallback`,
    /// so it never answers the requests of hooks that run with the default.
    public static func url(fallback: URL) -> URL {
        if let custom = ProcessInfo.processInfo.environment["HERDR_VIEW_DIR"], !custom.isEmpty {
            return URL(filePath: custom, directoryHint: .isDirectory)
        }
        return fallback
    }
}
