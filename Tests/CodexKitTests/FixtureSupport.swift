import Foundation
import HerdrKit
import Testing

/// A recorded app-server exchange from `Fixtures/` (`{recorded_with, note, messages: [{dir, msg}]}`).
struct Fixture {
    struct Message {
        var inbound: Bool
        var message: JSONValue
    }

    static let names = [
        "approval-command-app", "approval-file-change-tui", "command-output-delta", "handshake", "request-user-input",
        "resume-before-first-turn", "resume-full", "resume-paged", "settings-model-skills", "turn-interrupt",
        "turn-start-app", "turn-steer", "turn-tui-think", "turn-typed-in-pane",
    ]

    var messages: [Message]

    init(_ name: String) throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        let root = try JSONValue.parse(Data(contentsOf: url))
        messages = (root["messages"]?.arrayValue ?? []).map {
            Message(inbound: $0["dir"]?.stringValue == "in", message: $0["msg"] ?? .null)
        }
    }

    static func data(_ name: String, extension ext: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    /// Inbound notifications, in order, as `(method, params)`.
    var notifications: [(String, JSONValue)] {
        messages.compactMap { message in
            guard message.inbound, message.message["id"] == nil, let method = message.message["method"]?.stringValue else {
                return nil
            }
            return (method, message.message["params"] ?? [:])
        }
    }

    /// Inbound server requests, in order.
    var serverRequests: [(id: JSONValue, method: String, params: JSONValue)] {
        messages.compactMap { message in
            guard message.inbound, let id = message.message["id"], let method = message.message["method"]?.stringValue else {
                return nil
            }
            return (id, method, message.message["params"] ?? [:])
        }
    }

    /// Result of the client request named `method`.
    func result(of method: String) -> JSONValue? {
        guard let id = messages.first(where: { !$0.inbound && $0.message["method"]?.stringValue == method })?.message["id"] else {
            return nil
        }
        return messages.first { $0.inbound && $0.message["id"] == id && $0.message["method"] == nil }.flatMap {
            $0.message["result"] ?? $0.message["error"]
        }
    }
}

/// Polls `condition` until it holds or `timeout` passes.
func eventually(timeout: Duration = .seconds(3), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
