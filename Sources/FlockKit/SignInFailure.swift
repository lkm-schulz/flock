import AgentKit
import Foundation
import HerdrKit

/// A turn failed because the agent has no valid sign-in.
///
/// Matches only complete, known messages. A similar text of another error stays an error of the turn.
enum SignInFailure: Sendable, Equatable {
    /// The running process has other credentials than a new process of the agent, or none.
    case outdated
    /// The service refused the credentials.
    case refused

    /// Reads the error text of a turn: conversations keep only the text of a failure. The messages come from Codex
    /// 0.180.0 and Claude Code 2.1.356. Antigravity reports `AgentEvent.signedOut` instead.
    init?(_ provider: Provider, message: String) {
        // Codex adds details on further lines, and Flock marks repeated attempts.
        let line = String(message.split(whereSeparator: \.isNewline).first ?? "")
            .replacing(#/^(?:Retrying|Retry failed) · /#, with: "")
        switch provider {
        case .codex:
            if line.hasPrefix("unexpected status 401 Unauthorized: Missing bearer or basic authentication in header")
                || line == "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again." {
                self = .outdated
            } else if line.hasPrefix("unexpected status 401 Unauthorized: Incorrect API key provided") || Self.codex.contains(line) {
                self = .refused
            } else { return nil }
        case .claude:
            guard Self.claude.contains(line) || line.hasPrefix("Failed to authenticate. API Error: 401 ") else { return nil }
            self = .refused
        case .antigravity, .terminal: return nil
        }
    }

    init?(_ provider: Provider, notice: Notice) {
        guard notice.kind == .apiError else { return nil }
        self.init(provider, message: notice.text)
    }

    private static let codex: Set = [
        "Your access token could not be refreshed. Please log out and sign in again.",
        "Your access token could not be refreshed because your refresh token has expired. Please log out and sign in again.",
        "Your access token could not be refreshed because your refresh token was already used. Please log out and sign in again.",
        "Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again.",
        "Your authentication session could not be refreshed automatically. Please log out and sign in again.",
    ]

    private static let claude: Set = [
        "Not logged in · Please run /login",
        "Login expired · Please run /login",
        "OAuth token revoked · Please run /login",
        "Login reached its time limit · Please run /login",
        "Failed to authenticate: OAuth session expired and could not be refreshed",
        "Failed to authenticate: OAuth token revoked. Log in again.",
        "Failed to authenticate: this login reached its time limit · Sign in again to continue",
    ]

    /// The line that takes the place of the raw error.
    static func explanation(_ provider: Provider) -> ConversationItem.Content {
        .notice(Notice(kind: .info, text: "Stopped because \(provider.name) was signed out"))
    }
}

/// Antigravity refused a request for lack of a sign-in.
struct SignedOutError: LocalizedError {
    let errorDescription: String? = "Antigravity is signed out"

    /// Nil for another error: servers use -32000 for any error of their own.
    init?(_ error: JSONValue) {
        guard error["code"]?.intValue == -32000, error["message"]?.stringValue == "Authentication required" else { return nil }
    }

    init() {}
}
