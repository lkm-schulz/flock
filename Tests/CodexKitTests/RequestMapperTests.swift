import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct RequestMapperTests {
    private let session = AgentSessionID(kind: .codex, value: "thread")

    private func pending(_ fixture: String, _ method: String, item: ConversationItem? = nil) throws -> PendingRequest {
        let request = try #require(try Fixture(fixture).serverRequests.first { $0.method == method })
        return try #require(RequestMapper.request(
            id: request.id, method: request.method, params: request.params, session: session, item: { _ in item }, now: .now
        ))
    }

    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }

    @Test func commandApprovalOffersCodexDecisionsAndRepliesWithThem() throws {
        let pending = try pending("approval-command-app", "item/commandExecution/requestApproval")
        guard case let .approval(approval) = pending.request.kind, case .command = approval.subject else {
            Issue.record("expected command approval"); return
        }
        #expect(pending.request.id == RequestMapper.requestID(pending.rpcID))
        #expect(approval.options.contains { $0.role == .allowOnce })
        #expect(approval.options.map(\.role) == [.allowOnce, .allowAlways, .cancel])
        let accept = try #require(approval.options.first { $0.role == .allowOnce })
        let reply = try RequestMapper.reply(to: pending, with: .choose(optionID: accept.id))
        #expect(reply == ["decision": "accept"])
        #expect(try RequestMapper.reply(to: pending, with: .deny(message: "no")) == ["decision": "decline"])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: pending, with: .release) }
    }

    @Test func execpolicyAmendmentRoundTrips() throws {
        let amendment = try json(#"{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["git","status"]}}"#)
        let params: JSONValue = [
            "threadId": "t", "turnId": "u", "itemId": "c", "command": "git status", "availableDecisions": ["accept", amendment],
        ]
        let pending = try #require(RequestMapper.request(
            id: 7, method: "item/commandExecution/requestApproval", params: params, session: session, item: { _ in nil }, now: .now
        ))
        guard case let .approval(approval) = pending.request.kind else { Issue.record("expected approval"); return }
        let option = try #require(approval.options.first { $0.role == .allowAlways })
        #expect(option.label.contains("git status"))
        #expect(try RequestMapper.reply(to: pending, with: .choose(optionID: option.id)) == ["decision": amendment])
    }

    @Test func fileChangeApprovalTakesFilesFromTheItem() throws {
        let item = ConversationItem(id: "f", content: .tool(ToolUse(
            id: "f", name: "fileChange", kind: .edit([FileChange(path: "/w/a.txt")]), summary: "", status: .running
        )))
        let pending = try pending("approval-file-change-tui", "item/fileChange/requestApproval", item: item)
        guard case let .approval(approval) = pending.request.kind, case let .fileChange(files) = approval.subject else {
            Issue.record("expected file change approval"); return
        }
        #expect(files.map(\.path) == ["/w/a.txt"])
    }

    @Test func permissionsGrantRequestedScope() throws {
        let params = try json(
            #"{"threadId":"t","turnId":"u","itemId":"i","cwd":"/w","permissions":{"network":{"enabled":true}},"reason":"fetch"}"#
        )
        let pending = try #require(RequestMapper.request(
            id: 3, method: "item/permissions/requestApproval", params: params, session: session, item: { _ in nil }, now: .now
        ))
        #expect(try RequestMapper.reply(to: pending, with: .choose(optionID: "session"))
            == ["permissions": ["network": ["enabled": true]], "scope": "session"])
        #expect(try RequestMapper.reply(to: pending, with: .deny(message: "")) == ["permissions": [:], "scope": "turn"])
    }

    @Test func questionsAnswerByQuestionID() throws {
        let pending = try pending("request-user-input", "item/tool/requestUserInput")
        guard case let .questions(questions) = pending.request.kind else { Issue.record("expected questions"); return }
        let question = try #require(questions.first)
        let label = question.options.first?.label ?? "free text"
        let reply = try RequestMapper.reply(to: pending, with: .answer([question.id: [label]]))
        #expect(reply == ["answers": .object([question.id: ["answers": [.string(label)]]])])
        #expect(try RequestMapper.reply(to: pending, with: .deny(message: "")) == ["answers": [:]])
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: pending, with: .choose(optionID: "x")) }
    }

    @Test func unknownMethodIsNotMapped() {
        #expect(RequestMapper.request(
            id: 1, method: "item/unknown", params: [:], session: session, item: { _ in nil }, now: .now
        ) == nil)
    }

    @Test func networkApprovalWithoutCommandIsShown() throws {
        let params = try json(
            #"{"threadId":"t","turnId":"u","itemId":"c","startedAtMs":1,"command":null,"networkApprovalContext":{"host":"example.com","protocol":"https"},"availableDecisions":["accept","decline"]}"#
        )
        let pending = try #require(RequestMapper.request(
            id: 4, method: "item/commandExecution/requestApproval", params: params, session: session, item: { _ in nil }, now: .now
        ))
        guard case let .approval(approval) = pending.request.kind, case let .tool(name, _, summary, _) = approval.subject else {
            Issue.record("expected network approval"); return
        }
        #expect(name == "Network access")
        #expect(summary.contains("example.com"))
        #expect(try RequestMapper.reply(to: pending, with: .choose(optionID: #""accept""#)) == ["decision": "accept"])
    }

    @Test(arguments: [
        ("item/commandExecution/requestApproval", ["decision": "decline"] as JSONValue),
        ("item/permissions/requestApproval", ["permissions": [:], "scope": "turn"] as JSONValue),
        ("item/tool/requestUserInput", ["answers": [:]] as JSONValue),
        ("mcpServer/elicitation/request", ["action": "decline"] as JSONValue),
    ])
    func unreadableRequestIsShownAndDeniable(method: String, declined: JSONValue) throws {
        let params: JSONValue = ["threadId": "t", "turnId": "u", "itemId": "i"]
        let pending = try #require(RequestMapper.request(
            id: 5, method: method, params: params, session: session, item: { _ in nil }, now: .now
        ))
        guard case let .approval(approval) = pending.request.kind else { Issue.record("expected approval"); return }
        #expect(approval.options.map(\.role) == [.deny])
        #expect(try RequestMapper.reply(to: pending, with: .deny(message: "")) == declined)
        #expect(throws: AgentError.self) { try RequestMapper.reply(to: pending, with: .answer([:])) }
    }
}
