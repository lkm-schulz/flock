import AgentKit
import Foundation
import HerdrKit
import Testing
import TestSupport

private func agent(_ kind: String?, session: AgentSessionRef? = nil) -> Agent {
    Agent(
        id: PaneID(rawValue: "w1:p2"), terminalID: TerminalID(rawValue: "t"), workspaceID: WorkspaceID(rawValue: "w1"),
        tabID: TabID(rawValue: "w1:t1"), agent: kind, session: session
    )
}

/// Session implementing only the required members, to observe the protocol defaults.
private struct MinimalSession: AgentSession {
    var id = AgentSessionID(kind: "minimal", value: "1")
    var pane = PaneID(rawValue: "w1:p1")
    var capabilities: AgentCapabilities = []
    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> { AsyncThrowingStream { $0.finish() } }
    func status() -> AsyncStream<SessionStatus> { AsyncStream { $0.finish() } }
    func requests() -> AsyncStream<[AgentRequest]> { AsyncStream { $0.finish() } }
    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome { .accepted }
    func send(_ prompt: PromptSubmission) async throws {}
    func interrupt() async throws {}
    func setSetting(_ setting: AgentSettingID, to value: String) async throws {}
}

struct IdentityTests {
    @Test func sessionIDComesFromHerdrSessionRef() {
        let ref = AgentSessionRef(source: "herdr", agent: "codex", kind: "id", value: "thr_1")
        #expect(AgentSessionID(agent("codex", session: ref)) == AgentSessionID(kind: .codex, value: "thr_1"))
        let path = AgentSessionRef(source: "herdr", agent: "claude", kind: "path", value: "/x.jsonl")
        #expect(AgentSessionID(agent("claude", session: path)) == nil)
        #expect(AgentSessionID(agent("claude")) == nil)
        #expect(agent(nil).kind == nil)
    }

    @Test func registryRoutesByKindAndReplacesRegistrations() {
        let ref = AgentSessionRef(source: "herdr", agent: "codex", kind: "id", value: "thr_1")
        let codex = agent("codex", session: ref)
        var registry = AgentRegistry([FakeAgentIntegration(kind: .claude), FakeAgentIntegration(kind: .codex, displayName: "Old")])
        registry.register(FakeAgentIntegration(kind: .codex, displayName: "Codex"))
        #expect(registry.kinds == [.claude, .codex])
        #expect(registry.integration(for: .codex)?.displayName == "Codex")
        #expect(registry.sessionID(of: codex) == AgentSessionID(kind: .codex, value: "thr_1"))
        #expect(registry.session(for: codex)?.pane == codex.id)
        #expect(registry.session(for: agent("pi", session: ref)) == nil)
        #expect(registry.session(for: agent("codex")) == nil)
        // An integration ignores sessions Herdr reports for another kind.
        #expect(FakeAgentIntegration(kind: .claude).sessionID(of: codex) == nil)
        // Integrations without an agent keymap provide none.
        #expect(registry.integration(for: .codex)?.keymaps == nil)
    }
}

struct SessionDefaultTests {
    @Test func gatedMembersThrowUnsupportedByDefault() async throws {
        let session = MinimalSession()
        let subagent = Subagent(id: "s", entryID: "s", description: "A", state: .running)
        await #expect(throws: AgentError.unsupported("Rewind")) { try await session.rewind(beforePrompt: "p") }
        await #expect(throws: AgentError.unsupported("Compaction")) { try await session.compact() }
        await #expect(throws: AgentError.unsupported("Mode cycling")) { _ = try await session.cycleMode(pressing: []) }
        await #expect(throws: AgentError.unsupported("Subagent conversations")) {
            for try await _ in session.subagentConversation(subagent) {}
        }
        #expect(await session.commands(projectDirectory: nil).isEmpty)
        #expect(try await session.terminalDraft(items: []) == nil)
        #expect(!session.opensTerminalDialog(SlashCommand("model")))
        await #expect(throws: AgentError.self) { _ = try await session.terminalDialogIsOpen(.rewind) }
    }

    @Test func promptTextNormalizationCollapsesWhitespaceByDefault() {
        #expect(MinimalSession().normalizedPromptText("  fix\n\n the\ttests ") == "fix the tests")
    }

    @Test func deliveredWithProblemDescribesTheProblemOnly() {
        #expect(AgentError.deliveredWithProblem("The pane still shows the subagent.").errorDescription
            == "The pane still shows the subagent.")
    }
}

struct FakeSessionTests {
    let request = AgentRequest(
        id: "r1", session: AgentSessionID(kind: "fake", value: "session"), created: Date(timeIntervalSince1970: 1),
        kind: .approval(Approval(subject: .command(CommandRun(command: "rm -rf build")), options: [
            ApprovalOption(id: "accept", label: "Yes", role: .allowOnce),
            ApprovalOption(id: "decline", label: "No", role: .deny),
        ]))
    )

    @Test func respondRemovesTheRequest() async throws {
        let session = FakeAgentSession(capabilities: [], requests: [request], approvalOutcome: .needsTerminal)
        var updates = session.requests().makeAsyncIterator()
        #expect(await updates.next() == [request])
        #expect(try await session.respond(to: "r1", with: .choose(optionID: "accept")) == .needsTerminal)
        #expect(await updates.next() == [])
        #expect(session.responses == ["r1": .choose(optionID: "accept")])
        await #expect(throws: AgentError.requestGone(id: "r1")) {
            try await session.respond(to: "r1", with: .choose(optionID: "accept"))
        }
    }

    @Test func releaseNeedsItsCapability() async throws {
        let session = FakeAgentSession(capabilities: [], requests: [request])
        await #expect(throws: AgentError.unsupported("Release")) { try await session.respond(to: "r1", with: .release) }
        #expect(session.responses.isEmpty)
    }

    @Test func conversationStartsWithResetThenFollowsUpdates() async throws {
        let session = FakeAgentSession(items: [prompt("u")])
        var stream = session.conversation().makeAsyncIterator()
        #expect(try await stream.next() == .reset([prompt("u")], isComplete: true))
        session.send(.upsert([text("a", "Hi")]))
        #expect(try await stream.next() == .upsert([text("a", "Hi")]))
        #expect(session.current.items.map(\.id) == ["u", "a"])
    }

    @Test func cycleModeMovesToTheNextOption() async throws {
        let mode = AgentSetting(id: .mode, label: "Mode", options: [
            SettingOption(id: "default", label: "Default"), SettingOption(id: "plan", label: "Plan"),
        ], current: "plan")
        let session = FakeAgentSession(status: SessionStatus(settings: [mode]))
        #expect(try await session.cycleMode(pressing: []) == "default")
        #expect(session.calls == [.cycleMode([])])
        let limited = FakeAgentSession(capabilities: [.interrupt])
        await #expect(throws: AgentError.unsupported("Mode cycling")) { _ = try await limited.cycleMode(pressing: []) }
    }

    /// A daemon built before `isSecondary` encodes options without it; the app still decodes them.
    @Test func settingOptionDecodesWithoutSecondaryFlag() throws {
        let old = #"{"id":"opus","label":"Opus 5.5","style":{"standard":{}},"isSelectable":true}"#
        let option = try JSONDecoder().decode(SettingOption.self, from: Data(old.utf8))
        #expect(option == SettingOption(id: "opus", label: "Opus 5.5"))
        let secondary = SettingOption(id: "claude-opus-4-8", label: "Opus 4.8", isSecondary: true)
        #expect(try JSONDecoder().decode(SettingOption.self, from: JSONEncoder().encode(secondary)) == secondary)
    }

    @Test func settingValuesFallBackFromShortLabelToLabelToID() {
        var mode = AgentSetting(id: .mode, label: "Mode", options: [
            SettingOption(id: "default", label: "Ask Before Edits", shortLabel: "Ask"),
            SettingOption(id: "plan", label: "Plan", style: .plan),
            SettingOption(id: "dontAsk", label: "Don't Ask", isSelectable: false),
        ], current: "default")
        #expect(mode.currentOption?.style == .standard)
        #expect(mode.options.map(\.isSelectable) == [true, true, false])
        #expect(mode.displayValue == "Ask Before Edits")
        #expect(mode.compactValue == "Ask")
        mode.current = "plan"
        #expect(mode.compactValue == "Plan")
        mode.current = "dontAsk"
        #expect(mode.displayValue == "Don't Ask")
        #expect(mode.currentOption?.isSelectable == false)
        mode.current = "custom"
        #expect(mode.currentOption == nil)
        #expect(mode.compactValue == "custom")
        mode.currentLabel = "Custom"
        #expect(mode.compactValue == "Custom")
    }

    @Test func integrationStreamsFinishByDefault() async {
        let integration = FakeAgentIntegration()
        var requests = 0
        for await _ in integration.pendingRequests() { requests += 1 }
        var problems = 0
        for await _ in integration.problems() { problems += 1 }
        #expect(requests == 0 && problems == 0)
    }
}

struct SubagentListTests {
    @Test func groupsByTheLatestPromptOrSlashCommand() {
        let items = [
            ConversationItem(id: "p1", content: .userPrompt(UserPrompt(parts: [.typed("a")]))),
            ConversationItem(id: "r1", content: .assistantText("b")),
            ConversationItem(id: "c1", content: .slashCommand(SlashCommand("review"))),
            ConversationItem(id: "r2", content: .assistantText("c")),
        ]
        let agents = [
            Subagent(id: "run", entryID: "run", description: "A", state: .running, changedAt: 0),
            Subagent(id: "late", entryID: "late", description: "B", state: .completed, changedAt: 3),
            Subagent(id: "now", entryID: "now", description: "C", state: .failed, changedAt: 2),
            Subagent(id: "old", entryID: "old", description: "D", state: .completed, changedAt: 1),
        ]
        let list = SubagentList(subagents: agents, items: items)
        #expect(list.running.map(\.id) == ["run"])
        #expect(list.recent.map(\.id) == ["now", "late"])
        #expect(list.earlier.map(\.id) == ["old"])
        // Without a prompt every finished subagent counts as recent.
        #expect(SubagentList(subagents: agents, items: []).earlier.isEmpty)
    }
}
