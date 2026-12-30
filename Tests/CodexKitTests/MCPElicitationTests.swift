import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct MCPElicitationTests {
    private func pending(_ params: JSONValue) throws -> PendingRequest {
        try #require(RequestMapper.request(
            id: "request", method: "mcpServer/elicitation/request", params: params,
            session: .init(kind: .codex, value: "t"), item: { _ in nil }, now: .now
        ))
    }

    @Test func toolApprovalCanOnlyPersistAsOffered() throws {
        let request = try pending([
            "mode": "form", "serverName": "mail", "message": "Send the message?",
            "requestedSchema": ["type": "object", "properties": [:]],
            "_meta": ["codex_approval_kind": "mcp_tool_call", "tool_name": "send", "persist": ["session"],
                      "tool_params": ["recipient": "example@example.org"]],
        ])
        guard case let .approval(approval) = request.request.kind,
              case let .tool(name, _, _, input) = approval.subject else { Issue.record("Missing approval"); return }
        #expect(request.isApproval)
        #expect(name.contains("mail"))
        #expect(input["tool_params"]?["recipient"] == "example@example.org")
        #expect(approval.options.map(\.id) == ["accept", "session", "cancel"])
        #expect(try RequestMapper.reply(to: request, with: .choose(optionID: "accept")) == ["action": "accept"])
        #expect(try RequestMapper.reply(to: request, with: .choose(optionID: "session")) == ["action": "accept", "_meta": ["persist": "session"]])
        #expect(try RequestMapper.reply(to: request, with: .choose(optionID: "cancel")) ==
            ["action": "cancel", "_meta": ["codex_approval_cancellation_reason": "user"]])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .choose(optionID: "always")) }
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .answer([:])) }
    }

    @Test func formPreservesTypesAndValidatesBeforeSending() throws {
        let request = try pending([
            "mode": "form", "serverName": "inventory", "message": "Choose items",
            "requestedSchema": ["type": "object", "properties": [
                "tags": ["type": "array", "items": ["anyOf": [["const": "a", "title": "Alpha"], ["const": "b", "title": "Beta"]]], "maxItems": 1],
                "color": ["type": "string", "enum": ["r", "g"], "enumNames": ["Red", "Green"]],
                "enabled": ["type": "boolean"],
                "size": ["type": "integer", "minimum": 1],
                "cost": ["type": "number"],
                "name": ["type": "string", "maxLength": 8],
            ], "required": ["size"]],
        ])
        guard case let .questions(questions) = request.request.kind else { Issue.record("Missing questions"); return }
        #expect(questions.count == 6)
        #expect(questions.allSatisfy { $0.header.contains("inventory") })
        #expect(questions.first { $0.id == "color" }?.options.first?.description == "Red")
        #expect(!request.isApproval)
        #expect(try RequestMapper.reply(to: request, with: .answer(["size": ["1"]])) == ["action": "accept", "content": ["size": 1]])
        let result = try RequestMapper.reply(to: request, with: .answer([
            "tags": ["a"], "enabled": ["No"], "cost": ["1.5"], "size": ["2"], "name": ["test"], "color": ["r"],
        ]))
        #expect(result["content"] == ["tags": ["a"], "enabled": false, "cost": 1.5, "size": 2, "name": "test", "color": "r"])
        #expect(try RequestMapper.reply(to: request, with: .deny(message: "")) == ["action": "decline"])
        #expect(try RequestMapper.reply(to: request, with: .choose(optionID: "cancel")) == ["action": "cancel"])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .choose(optionID: "accept")) }
        for answers: [String: [String]] in [
            [:], ["size": ["0"]], ["size": ["1"], "tags": ["a", "b"]], ["size": ["2"], "enabled": ["invalid"]],
            ["size": ["1"], "cost": ["nan"]], ["size": ["2"], "name": ["123456789"]], ["size": ["1"], "unknown": ["x"]],
        ] {
            #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .answer(answers)) }
        }
    }

    private func field(_ schema: JSONValue) throws -> PendingRequest {
        try pending(["mode": "form", "serverName": "s", "message": "Enter a value", "requestedSchema": [
            "type": "object", "properties": ["value": schema], "required": ["value"],
        ]])
    }

    @Test func numericAnswersKeepExactBoundsAndValues() throws {
        for type in ["integer", "number"] {
            let request = try field(["type": .string(type), "maximum": 9007199254740992])
            #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .answer(["value": ["9007199254740993"]])) }
            let large = try field(["type": .string(type), "minimum": 9007199254740993])
            #expect(try RequestMapper.reply(to: large, with: .answer(["value": ["9007199254740993"]]))["content"]?["value"] == .int(9007199254740993))
        }
        let number = try field(["type": "number"])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: number, with: .answer(["value": ["1.00000000000000001"]])) }
    }

    @Test func requiredEmptyValuesRemainDistinctFromMissingFields() throws {
        let array = try field(["type": "array", "items": ["enum": ["a", "b"]], "maxItems": 0])
        #expect(try RequestMapper.reply(to: array, with: .answer(["value": []]))["content"] == ["value": []])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: array, with: .answer([:])) }
        let string = try field(["type": "string", "maxLength": 0])
        #expect(try RequestMapper.reply(to: string, with: .answer(["value": [""]]))["content"] == ["value": ""])
    }

    @Test(arguments: [
        ("email", "a+b@example.org", "missing@"),
        ("date", "2024-02-29", "2025-02-29"),
        ("date-time", "2026-03-01T10:12:34.120+01:00", "2026-03-01T10:12:34"),
        ("uri", "https://example.org/a", "relative/path"),
    ])
    func formattedStringsValidateBeforeAcceptance(format: String, valid: String, invalid: String) throws {
        let request = try field(["type": "string", "format": .string(format)])
        #expect(try RequestMapper.reply(to: request, with: .answer(["value": [valid]]))["content"]?["value"] == .string(valid))
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .answer(["value": [invalid]])) }
    }

    @Test(arguments: [
        ["type": "string", "pattern": "^B"] as JSONValue, ["type": "integer", "minimum": "1"],
        ["type": "number", "maximum": 1, "minimum": 2], ["type": "string", "minLength": -1],
        ["type": "array", "items": ["enum": ["A"], "pattern": "foo"]],
    ])
    func unsupportedConstraintsDecline(_ schema: JSONValue) throws {
        #expect(try field(schema).unreadable)
    }

    @Test func urlRequiresExplicitConsent() throws {
        let request = try pending(["mode": "url", "serverName": "s", "message": "Sign in", "elicitationId": "e", "url": "https://example.org/a"])
        guard case let .approval(approval) = request.request.kind else { Issue.record("Missing URL approval"); return }
        #expect(approval.destination?.absoluteString == "https://example.org/a")
        for action in ["accept", "decline", "cancel"] {
            #expect(try RequestMapper.reply(to: request, with: .choose(optionID: action)) == ["action": .string(action)])
        }
    }

    @Test(arguments: [
        ["mode": "url", "url": "file:///etc/hosts", "elicitationId": "e"] as JSONValue,
        ["mode": "url", "url": "https://host@other.org", "elicitationId": "e"],
        ["mode": "form", "requestedSchema": ["type": "object", "properties": [:]],
         "_meta": ["codex_approval_kind": "tool_suggestion", "tool_type": "plugin", "suggest_type": "install"]],
        ["mode": "openai/userVerification", "challenge": "proof"],
        ["mode": "form", "requestedSchema": ["type": "object", "properties": [:], "required": ["missing"]]],
        ["mode": "form", "requestedSchema": ["type": "object", "properties": ["secret": ["type": "string", "format": "password"]]]],
    ])
    func unsupportedRequestsCanOnlyBeDenied(_ fields: JSONValue) throws {
        var params = try #require(fields.objectValue)
        params["message"] = "Confirm"
        params["serverName"] = "s"
        let request = try pending(.object(params))
        #expect(request.unreadable)
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: request, with: .choose(optionID: "accept")) }
        #expect(try RequestMapper.reply(to: request, with: .choose(optionID: "deny")) == ["action": "decline"])
    }
}
