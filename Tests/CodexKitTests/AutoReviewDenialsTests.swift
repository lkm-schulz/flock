import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct AutoReviewDenialsTests {
    private let session = AgentSessionID(kind: .codex, value: "t")

    private func review(_ id: String, _ action: JSONValue, status: String = "denied") throws -> ApprovalReview {
        try JSONValue.object([
            "threadId": "t", "turnId": "u", "reviewId": .string(id), "targetItemId": "call", "startedAtMs": 1,
            "completedAtMs": 2, "decisionSource": "agent",
            "review": ["status": .string(status), "riskLevel": "high", "userAuthorization": "low", "rationale": "No."],
            "action": action,
        ]).decode(ApprovalReview.self)
    }

    private func labels(_ denials: AutoReviewDenials) -> [String] {
        guard case let .questions(questions) = denials.request?.kind else { return [] }
        return questions[0].options.map(\.label)
    }

    @Test func commandDetailsKeepLineBreaksSeparateFromSummaries() throws {
        let script = "pwd\nls"
        let shell = try review("a", ["type": "command", "command": .string(script)])
        #expect(shell.command == script)
        #expect(shell.summary == "pwd ls")
        let exec = try review("b", ["type": "execve", "argv": ["sh", "-c", .string(script)]])
        #expect(exec.command == "sh -c pwd\nls")
        #expect(try review("c", ["type": "networkAccess", "target": "example.com"]).command == nil)
    }

    @Test func keepsTheNewestDenials() throws {
        var denials = AutoReviewDenials()
        for index in 0 ..< 12 { denials.record(try review("r\(index)", ["type": "command", "command": .string("c\(index)")])) }
        denials.record(try review("late", ["type": "command", "command": "late"], status: "timedOut"))
        #expect(denials.recent.map(\.reviewId) == (2 ..< 12).reversed().map { "r\($0)" })
    }

    @Test func optionsNameDistinctActionsAndStayAsOffered() throws {
        var denials = AutoReviewDenials()
        denials.record(try review("a", ["type": "command", "command": "ls", "cwd": "/a"]))
        denials.record(try review("a2", ["type": "command", "command": "ls", "cwd": "/a"]))
        denials.record(try review("b", ["type": "command", "command": "ls", "cwd": "/b"]))
        let offered = denials.offer(session: session, now: Date())
        #expect(offered)
        #expect(labels(denials) == ["ls", "ls (2)"])
        denials.record(try review("c", ["type": "command", "command": "ls", "cwd": "/c"]))
        #expect(labels(denials) == ["ls", "ls (2)"])
        let taken = denials.take("ls (2)")
        #expect(taken?.reviewId == "a2")
        #expect(denials.request == nil)
        #expect(denials.recent.map(\.reviewId) == ["c", "b"])
    }

    @Test func eventHoldsTheCoreNames() throws {
        let command = try review("r", ["type": "command", "source": "unifiedExec", "command": "echo aB", "cwd": "/Work Dir"])
        #expect(command.assessmentEvent == [
            "id": "r", "turn_id": "u", "target_item_id": "call", "started_at_ms": 1, "completed_at_ms": 2, "status": "denied",
            "risk_level": "high", "user_authorization": "low", "rationale": "No.", "decision_source": "agent",
            "action": ["type": "command", "source": "unified_exec", "command": "echo aB", "cwd": "/Work Dir"],
        ])
    }

    @Test(arguments: [
        (["type": "writeStdin", "approvalId": "a", "processId": "1", "stdin": "yB", "cwd": "/w d"],
         ["type": "write_stdin", "approval_id": "a", "process_id": "1", "stdin": "yB", "cwd": "file:///w%20d"]),
        (["type": "networkAccess", "target": "h:1", "host": "h", "protocol": "socks5Tcp", "port": 1],
         ["type": "network_access", "target": "h:1", "host": "h", "protocol": "socks5_tcp", "port": 1]),
        (["type": "mcpToolCall", "server": "s", "toolName": "getIt", "connectorId": nil, "connectorName": nil, "toolTitle": nil],
         ["type": "mcp_tool_call", "server": "s", "tool_name": "getIt"]),
        (["type": "requestPermissions", "reason": nil, "permissions": ["network": nil, "fileSystem": [
            "read": ["/r"], "write": nil, "entries": [["path": ["type": "path", "path": "/r"], "access": "read"]],
         ]]],
         ["type": "request_permissions", "permissions": ["file_system": [
             "entries": [["path": ["type": "path", "path": "/r"], "access": "read"]],
         ]]]),
    ] as [(JSONValue, JSONValue)])
    func eventActionsHoldTheCoreNames(action: JSONValue, expected: JSONValue) throws {
        #expect(try review("r", action).assessmentEvent["action"] == expected)
    }
}
