import Foundation
import HerdrKit

/// Account in the `auth.json` of Codex, which a newly started Codex process uses. Holds identity claims only: a token
/// refresh changes the file, but not the identity. Tokens never leave `init`.
enum CodexIdentity: Equatable {
    case apiKey
    case chatGPT(email: String?, user: String?)

    /// Nil when the file names no account that `differs` can compare, also when Codex keeps its credentials in the Keychain.
    init?(authFile: URL) {
        guard let data = try? Data(contentsOf: authFile), let file = try? JSONValue.parse(data) else { return nil }
        switch file["auth_mode"]?.stringValue {
        case "apikey": self = .apiKey
        case "chatgpt", nil:
            guard let token = file["tokens"]?["id_token"]?.stringValue else {
                guard file["OPENAI_API_KEY"]?.stringValue != nil else { return nil }
                self = .apiKey
                return
            }
            guard let claims = Self.claims(token) else { return nil }
            let auth = claims["https://api.openai.com/auth"]
            self = .chatGPT(
                email: claims["email"]?.stringValue ?? claims["https://api.openai.com/profile"]?["email"]?.stringValue,
                user: auth?["chatgpt_user_id"]?.stringValue ?? auth?["user_id"]?.stringValue
            )
        default: return nil
        }
    }

    var name: String? {
        switch self {
        case .apiKey: "API key"
        case .chatGPT(let email, _): email
        }
    }

    /// Whether `reply` to `account/read` names another account. Unknown values never count as a difference.
    func differs(from reply: JSONValue) -> Bool {
        switch (self, reply["account"]?["type"]?.stringValue) {
        case (.apiKey, "chatgpt"), (.chatGPT, "apiKey"): return true
        case let (.chatGPT(email, user), "chatgpt"):
            if let email, let running = reply["account"]?["email"]?.stringValue { return email.lowercased() != running.lowercased() }
            if let user, let running = reply["userId"]?.stringValue { return user != running }
            return false
        default: return false
        }
    }

    private static func claims(_ token: String) -> JSONValue? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacing("-", with: "+").replacing("_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        return Data(base64Encoded: String(payload)).flatMap { try? JSONValue.parse($0) }
    }
}
