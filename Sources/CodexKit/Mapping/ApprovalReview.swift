import Foundation
import HerdrKit

/// A finished auto-review of an approval request (`item/autoApprovalReview/completed`).
struct ApprovalReview: Decodable, Sendable, Hashable {
    struct Verdict: Decodable, Sendable, Hashable {
        /// `approved`, `denied`, `timedOut` or `aborted`.
        var status: String
        var riskLevel: String?
        var userAuthorization: String?
        var rationale: String?
    }

    var threadId: String
    var turnId: String
    var reviewId: String
    var targetItemId: String?
    var startedAtMs: Int?
    var completedAtMs: Int?
    var decisionSource: String?
    var review: Verdict
    /// What Codex wanted to do; the fields depend on `type`.
    var action: JSONValue

    static let completed = "item/autoApprovalReview/completed"

    var timedOut: Bool { review.status == "timedOut" }
    var denied: Bool { review.status == "denied" }

    var command: String? {
        switch action["type"]?.stringValue {
        case "command": return action["command"]?.stringValue
        case "execve":
            let argv = action["argv"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return argv.isEmpty ? action["program"]?.stringValue : argv.joined(separator: " ")
        default: return nil
        }
    }

    /// The reviewed action in one line.
    var summary: String {
        func text(_ key: String) -> String? { action[key]?.stringValue }
        func texts(_ key: String) -> [String] { action[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        let summary: String? = switch text("type") {
        case "command", "execve": command
        case "writeStdin": text("stdin").map { "terminal input \($0.debugDescription)" }
        case "applyPatch": "changes to " + texts("files").joined(separator: ", ")
        case "networkAccess": text("target").map { "network access to \($0)" }
        case "mcpToolCall": text("toolName").map { "\($0) on \(text("connectorName") ?? text("server") ?? "MCP server")" }
        case "requestPermissions": text("reason") ?? "additional permissions"
        default: nil
        }
        return summary?.split(whereSeparator: \.isNewline).joined(separator: " ") ?? ItemMapper.oneLine(action)
    }

    /// The review as `thread/approveGuardianDeniedAction` takes it: the core `GuardianAssessmentEvent`, whose names and
    /// enum values are snake_case, unlike the notification.
    var assessmentEvent: JSONValue {
        var fields = action.objectValue ?? [:]
        for key in ["type", "source", "protocol"] {
            if let value = fields[key]?.stringValue { fields[key] = .string(Self.snakeCase(value)) }
        }
        // The core takes a `file:` URI here and a path in the other actions.
        if fields["type"] == "write_stdin", let cwd = fields["cwd"]?.stringValue, cwd.hasPrefix("/") {
            fields["cwd"] = .string(URL(filePath: cwd, directoryHint: .notDirectory).absoluteString)
        }
        // The core rejects the legacy `read` and `write` lists beside `entries`, which hold the same paths.
        if var permissions = fields["permissions"]?.objectValue, var files = permissions["fileSystem"]?.objectValue,
           files["entries"]?.arrayValue != nil {
            files["read"] = nil
            files["write"] = nil
            permissions["fileSystem"] = .object(files)
            fields["permissions"] = .object(permissions)
        }
        let event: [String: JSONValue] = [
            "id": .string(reviewId), "turnId": .string(turnId), "status": .string(Self.snakeCase(review.status)),
            "targetItemId": targetItemId.map(JSONValue.string) ?? .null,
            "startedAtMs": startedAtMs.map(JSONValue.int) ?? .null,
            "completedAtMs": completedAtMs.map(JSONValue.int) ?? .null,
            "decisionSource": decisionSource.map(JSONValue.string) ?? .null,
            "riskLevel": review.riskLevel.map(JSONValue.string) ?? .null,
            "userAuthorization": review.userAuthorization.map(JSONValue.string) ?? .null,
            "rationale": review.rationale.map(JSONValue.string) ?? .null,
            "action": .object(fields),
        ]
        return Self.snakeCaseKeys(.object(event))
    }

    /// Snake-case keys at every level, without null fields.
    private static func snakeCaseKeys(_ value: JSONValue) -> JSONValue {
        switch value {
        case let .object(fields):
            .object(Dictionary(uniqueKeysWithValues: fields.filter { $0.value != .null }.map {
                (snakeCase($0.key), snakeCaseKeys($0.value))
            }))
        case let .array(values): .array(values.map(snakeCaseKeys))
        default: value
        }
    }

    private static func snakeCase(_ name: String) -> String {
        name.reduce(into: "") { result, character in
            if character.isUppercase { result += "_" + character.lowercased() } else { result.append(character) }
        }
    }
}
