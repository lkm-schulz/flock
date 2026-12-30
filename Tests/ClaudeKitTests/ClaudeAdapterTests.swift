@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import TestSupport
import Testing

private let claudeID = ClaudeSessionID(rawValue: "s1")

private func permission(_ id: String = "r1", tool: String = "Bash", input: JSONValue = ["command": "ls"],
                        suggestions: [JSONValue] = [], in session: ClaudeSessionID = claudeID) -> HookRequest {
    HookRequest(
        id: id, sessionID: session, created: Date(timeIntervalSince1970: 1),
        kind: .permission(tool: tool, summary: "ls", input: input), toolUseID: "toolu_\(id)",
        permissionSuggestions: suggestions
    )
}

private let plan = HookRequest(
    id: "p1", sessionID: claudeID, created: Date(timeIntervalSince1970: 1), kind: .plan("# Plan", input: [:])
)

private let question = HookRequest(
    id: "q1", sessionID: claudeID, created: Date(timeIntervalSince1970: 1),
    kind: .question([.init(question: "Which?", header: "Pick", options: [.init(label: "A")])], input: [:])
)

struct ClaudeRequestsTests {
    @Test func permissionOffersAllowSuggestionsAndDenyWithToolKind() throws {
        let suggestion: JSONValue = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]
        let request = ClaudeRequests.request(permission(suggestions: [suggestion]))
        #expect(request.session == AgentSessionID(kind: .claude, value: "s1"))
        #expect(request.itemID == "toolu_r1")
        guard case let .approval(approval) = request.kind, case let .tool(name, kind, summary, _) = approval.subject else {
            Issue.record("not a tool approval: \(request.kind)")
            return
        }
        #expect(name == "Bash")
        #expect(summary == "ls")
        guard case let .command(run) = kind else { Issue.record("kind \(kind)"); return }
        #expect(run.command == "ls")
        #expect(approval.options.map(\.id) == ["allow", "suggestion-0", "deny"])
        #expect(approval.options.map(\.role) == [.allowOnce, .allowAlways, .deny])
        #expect(approval.options[1].label == PermissionSuggestion.title(for: suggestion))
    }

    @Test func permissionDecisions() throws {
        let suggestion: JSONValue = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]
        let hook = permission(suggestions: [suggestion])
        #expect(try ClaudeRequests.decision(for: .choose(optionID: "allow"), to: hook) == .allow)
        #expect(try ClaudeRequests.decision(for: .choose(optionID: "suggestion-0"), to: hook) == .allowApplying([suggestion]))
        #expect(try ClaudeRequests.decision(for: .choose(optionID: "deny"), to: hook)
            == .deny(message: "The user denied this in Flock."))
        #expect(try ClaudeRequests.decision(for: .deny(message: "No"), to: hook) == .deny(message: "No"))
        #expect(try ClaudeRequests.decision(for: .release, to: hook) == .release)
        #expect(throws: AgentError.self) { try ClaudeRequests.decision(for: .choose(optionID: "suggestion-1"), to: hook) }
        #expect(throws: AgentError.self) { try ClaudeRequests.decision(for: .answer([:]), to: hook) }
    }

    @Test func planOptionsInMenuOrderAndDecisions() throws {
        guard case let .plan(markdown, options) = ClaudeRequests.request(plan).kind else {
            Issue.record("not a plan")
            return
        }
        #expect(markdown == "# Plan")
        #expect(options.map(\.id) == ["acceptEdits", "default", "keepPlanning", "auto", "bypassPermissions"])
        #expect(options.map(\.label) == [
            "Approve and Accept Edits", "Approve", "Keep Planning", "Approve in Auto Mode", "Approve and Bypass Permissions",
        ])
        #expect(try ClaudeRequests.decision(for: .choose(optionID: "auto"), to: plan) == .approvePlan(mode: .auto))
        #expect(try ClaudeRequests.decision(for: .choose(optionID: "keepPlanning"), to: plan) == .deny(message: "Keep planning."))
        #expect(throws: AgentError.self) { try ClaudeRequests.decision(for: .choose(optionID: "allow"), to: plan) }
    }

    @Test func questionsKeyedByQuestionText() throws {
        guard case let .questions(questions) = ClaudeRequests.request(question).kind else {
            Issue.record("not questions")
            return
        }
        #expect(questions.map(\.id) == ["Which?"])
        #expect(questions[0].header == "Pick")
        #expect(questions[0].options.map(\.label) == ["A"])
        #expect(try ClaudeRequests.decision(for: .answer(["Which?": ["A"]]), to: question) == .answer(["Which?": ["A"]]))
        #expect(try ClaudeRequests.decision(for: .deny(message: "Skip"), to: question) == .deny(message: "Skip"))
    }
}

struct ClaudeConversationTests {
    @Test func itemsKeepEntryOrderAndIDs() {
        let entries = Transcript(records: Fixtures.transcriptRecords).entries
        let items = ClaudeConversation.items(entries)
        #expect(items.map(\.id) == entries.map(\.id))
        let tool = items.compactMap { item -> ToolUse? in
            if case let .tool(tool) = item.content { tool } else { nil }
        }.first
        #expect(tool?.status == .completed)
        #expect(tool?.output == "ok")
    }

    @Test func slashCommandNamesLoseTheirSlash() {
        let entry = TranscriptEntry(id: "c1", content: .slashCommand(name: "/model", arguments: "opus"))
        #expect(ClaudeConversation.item(entry).content == .slashCommand(SlashCommand("model", arguments: "opus")))
    }

    @Test func mcpToolNamesSplitIntoServerAndTool() {
        #expect(ClaudeConversation.mcp("mcp__linear-server__get_issue") == .mcp(server: "linear-server", tool: "get_issue"))
        #expect(ClaudeConversation.mcp("Bash") == nil)
    }
}
