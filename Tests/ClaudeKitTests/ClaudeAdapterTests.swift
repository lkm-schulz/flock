@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Synchronization
import TestSupport
import Testing

private let claudeID = ClaudeSessionID(rawValue: "s1")
private let pane = PaneID(rawValue: "w1:p1")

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
            == .deny(message: "The user denied this in HerdrView."))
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

/// Integration over fakes; `status` sets the Herdr agent status the approval check reads.
private final class StatusBox: Sendable {
    let value = Mutex(AgentStatus.idle)
}

private struct Harness {
    let transcripts = FakeTranscriptSource(initial: [TranscriptID(session: claudeID): Fixtures.transcriptRecords])
    let hooks: FakeHookBridge
    let controller = FakeAgentController()
    let input = FakeHerdrCommands()
    let agentStatus = StatusBox()
    let integration: ClaudeIntegration

    init(pending: [HookRequest] = []) {
        hooks = FakeHookBridge(pending: pending)
        let status = agentStatus
        integration = ClaudeIntegration(
            sources: ClaudeSessionSources(
                transcripts: transcripts, liveStreams: FakeLiveStreamSource(), compactions: FakeCompactionSource(),
                status: FakeStatusSource(), agentWorking: { _ in false }
            ),
            hooks: hooks, controller: controller, input: input, screens: FakePaneScreenReader(),
            slashCommands: FakeSlashCommandCatalog(), subagents: FakeSubagentActivitySource(),
            sessionStarts: FakeSessionStartSource(), keymaps: nil,
            agentStatus: { _ in status.value.withLock { $0 } }
        )
    }

    var session: any AgentSession {
        integration.session(AgentSessionID(kind: .claude, value: "s1"), pane: pane)
    }
}

struct ClaudeSessionTests {
    @Test func conversationStartsWithResetThenSendsChanges() async throws {
        let harness = Harness()
        var updates = harness.session.conversation().makeAsyncIterator()
        guard case let .reset(items, isComplete) = try await updates.next() else {
            Issue.record("first update is not a reset")
            return
        }
        #expect(isComplete)
        #expect(items.map(\.id) == Transcript(records: Fixtures.transcriptRecords).entries.map(\.id))
        let records = TranscriptParser.records(line: Data(
            #"{"type":"assistant","uuid":"a3","timestamp":"2026-11-17T10:00:07.000Z","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"More."}]}}"#.utf8
        ))
        let added = Transcript(records: records).entries.map(\.id)
        try #require(!added.isEmpty)
        harness.transcripts.append(records, to: TranscriptID(session: claudeID))
        while let update = try await updates.next() {
            if case let .upsert(upserted) = update {
                #expect(upserted.map(\.id) == added)
                break
            }
        }
    }

    @Test func requestsListOnlyTheSession() async {
        let harness = Harness(pending: [permission("r1"), permission("r2", in: ClaudeSessionID(rawValue: "other"))])
        var requests = harness.session.requests().makeAsyncIterator()
        #expect(await requests.next()?.map(\.id) == ["r1"])
    }

    @Test func respondToMissingRequestThrowsRequestGone() async {
        let harness = Harness()
        await #expect(throws: AgentError.requestGone(id: "nope")) {
            _ = try await harness.session.respond(to: "nope", with: .choose(optionID: "allow"))
        }
    }

    @Test func denyReturnsAcceptedWithoutCheck() async throws {
        let harness = Harness(pending: [permission()])
        let outcome = try await harness.session.respond(to: "r1", with: .choose(optionID: "deny"))
        #expect(outcome == .accepted)
        #expect(harness.hooks.responses["r1"] == .deny(message: "The user denied this in HerdrView."))
    }

    @Test func approvalLeavingBlockedIsAccepted() async throws {
        let harness = Harness(pending: [permission()])
        harness.agentStatus.value.withLock { $0 = .working }
        #expect(try await harness.session.respond(to: "r1", with: .choose(optionID: "allow")) == .accepted)
        #expect(harness.hooks.responses["r1"] == .allow)
    }

    @Test func approvalStayingBlockedNeedsTerminal() async throws {
        let harness = Harness(pending: [permission()])
        harness.agentStatus.value.withLock { $0 = .blocked }
        #expect(try await harness.session.respond(to: "r1", with: .choose(optionID: "allow")) == .needsTerminal)
    }

    @Test func sendPastesFilesBeforeThePrompt() async throws {
        let harness = Harness()
        try await harness.session.send(PromptSubmission(text: "Look", files: [URL(fileURLWithPath: "/tmp/a.png")]))
        #expect(harness.input.calls == [.sendText("\u{1b}[200~/tmp/a.png \u{1b}[201~", pane)])
        #expect(harness.controller.calls == [.prompt("Look", AgentTarget(pane: pane, session: claudeID))])
    }

    @Test func discardQueuedPromptsCountsLines() async throws {
        let harness = Harness()
        try await harness.session.discardQueuedPrompts(["one\ntwo", "three"])
        #expect(harness.controller.calls == [.discardQueuedPrompts(lines: 3, AgentTarget(pane: pane, session: claudeID))])
    }

    @Test func modeSettingRejectsUnknownValues() async throws {
        let harness = Harness()
        try await harness.session.setSetting(.mode, to: "plan")
        #expect(harness.controller.calls == [.setPermissionMode(.plan, AgentTarget(pane: pane, session: claudeID))])
        await #expect(throws: AgentError.self) { try await harness.session.setSetting(.mode, to: "sideways") }
    }

    /// Claude Code sessions keep every key route the Claude Code keymap had before the capability gate.
    @Test func capabilitiesAllowEveryRoutedKeyAction() {
        let capabilities = Harness().session.capabilities
        let keymap = AgentKeymap(claude: .defaults)
        for binding in keymap.routing where binding.action != nil {
            #expect(keymap.action(named: binding.name, capabilities: capabilities) == binding.action, "\(binding.name)")
        }
    }

    @Test func capabilitiesQueuePromptsAndLeaveOutRewind() {
        let capabilities = Harness().session.capabilities
        #expect(capabilities.contains(.queuedPrompts))
        #expect(!capabilities.contains(.rewind))
        #expect(capabilities.contains(.terminalDialogs))
    }
}
