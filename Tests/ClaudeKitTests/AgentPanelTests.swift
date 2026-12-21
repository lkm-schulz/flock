@testable import ClaudeKit
import AgentKit
import HerdrKit
import Synchronization
import Testing

/// Agent panel of Claude Code 2.1.326 as observed live (`docs/research/claude-code.md`): key handling and screen.
private final class SimulatedPanel: PaneInput, PaneScreenReader {
    enum Focus: Equatable { case prompt, shells, row(Int) }

    struct State {
        var labels: [String]
        /// Description of each agent, shown in the top border of the prompt box while its transcript is open.
        var titles: [String]
        var shells: Bool
        var focus = Focus.prompt
        var viewed = 0
        var prompt = ""
        /// Messages submitted, with the label of the agent the prompt showed.
        var sent: [(agent: String, text: String)] = []
        var stopped = false
        var recalledHistory = false
        /// Screen as drawn before the last key; reads return it `lag` times after each key.
        var stale: String?
        var staleReads = 0
    }

    let state: Mutex<State>
    let lag: Int

    /// `agents`: row label and description of each agent.
    init(agents: [(label: String, description: String)], shells: Bool = false, prompt: String = "", lag: Int = 1) {
        state = Mutex(State(labels: ["main"] + agents.map(\.label), titles: [""] + agents.map(\.description), shells: shells, prompt: prompt))
        self.lag = lag
    }

    var snapshot: (focus: Focus, viewed: Int, sent: [String], stopped: Bool, recalledHistory: Bool) {
        state.withLock { ($0.focus, $0.viewed, $0.sent.map { "\($0.agent): \($0.text)" }, $0.stopped, $0.recalledHistory) }
    }

    func prompt(_ text: String, to pane: PaneID) async throws {
        state.withLock { state in
            state.sent.append((state.labels[state.viewed], state.prompt + text))
            state.prompt = ""
            state.focus = .prompt
        }
    }

    func sendText(_ text: String, to pane: PaneID) async throws {
        state.withLock { state in
            state.prompt += text.replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "")
            state.focus = .prompt
        }
    }

    func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws {
        state.withLock { state in
            state.stale = Self.render(state)
            state.staleReads = lag
            for key in keys { Self.press(key, in: &state) }
        }
    }

    private static func press(_ key: PaneKey, in state: inout State) {
        let last = state.labels.count - 1
        switch (key.rawValue, state.focus) {
        case ("down", .prompt) where state.prompt.isEmpty: state.focus = state.shells ? .shells : .row(0)
        case ("down", .shells): state.focus = .row(0)
        case let ("down", .row(index)): state.focus = .row(min(index + 1, last))
        case ("up", .prompt):
            state.recalledHistory = true
            state.prompt = "earlier prompt"
        case ("up", .shells): state.focus = .prompt
        case ("up", .row(0)): state.focus = state.shells ? .shells : .prompt
        case let ("up", .row(index)): state.focus = .row(index - 1)
        case let ("enter", .row(index)): state.viewed = index
        case ("esc", .prompt) where state.viewed != 0: state.stopped = true
        case ("esc", _): state.focus = .prompt
        default: break
        }
    }

    func visibleText(of pane: PaneID, lines: Int) async throws -> String {
        state.withLock { state in
            if state.staleReads > 0, let stale = state.stale {
                state.staleReads -= 1
                return stale
            }
            return Self.render(state)
        }
    }

    private static func render(_ state: State) -> String {
        let hint = switch state.focus {
        case .prompt: "⏵⏵ auto mode on (shift+tab to cycle)\(state.shells ? " · 2 shells" : "") · ↓ to manage"
        case .shells: "enter to view tasks"
        case .row: "↑/↓ to select · enter to view"
        }
        let label = state.viewed == 0 ? "" : " \(state.titles[state.viewed]) ─"
        var lines = ["  earlier output", "", "──────────\(label)", "❯ \(state.prompt)", "──────────", "  Haiku | 54.5k | 5m", "  \(hint)", ""]
        for (index, text) in state.labels.enumerated() {
            let marker = state.focus == .row(index) ? "❯ " : "  "
            lines.append("\(marker)\(index == state.viewed ? "⏺" : "◯") \(text)")
        }
        return lines.joined(separator: "\n")
    }
}

private func subagent(_ description: String, type: String? = "general-purpose") -> Subagent {
    Subagent(id: "toolu_\(description)", entryID: "e", agentType: type, description: description, isBackground: true, state: .running)
}

private func controller(_ panel: SimulatedPanel) -> PaneAgentController {
    var controller = PaneAgentController(input: panel, screens: panel)
    controller.pollInterval = .milliseconds(1)
    return controller
}

@Suite struct AgentPanelTests {
    @Test func readsRowsSelectionAndViewedAgent() throws {
        let screen = """
        ─────────────────────────────────────────── Sleeper B ─
        ❯ Message @general-purpose…
        ───────────────────────────────────────────────────────
          Haiku 5.5 (medium) | 54.5k | ⎇ no git (no git) | 5m
          ↑/↓ to select · enter to view

        ❯ ◯ main
          ⏺ general-purpose  Sleeper B                     4m 5s · ↓ 43.0k tokens
          ◯ general-purpose  waiting on 1 shell · Sleeper A · since 4:34 PM

        """
        let panel = AgentPanel(screen: screen)
        #expect(panel.rows.map(\.label) == [
            "main", "general-purpose  Sleeper B                     4m 5s · ↓ 43.0k tokens",
            "general-purpose  waiting on 1 shell · Sleeper A · since 4:34 PM",
        ])
        #expect(panel.selectedIndex == 0)
        #expect(panel.viewedIndex == 1)
        #expect(!panel.showsMain)
        #expect(panel.isFocused)
        #expect(panel.viewedTitle == "Sleeper B")
        #expect(panel.shows(agent: "Sleeper B"))
        #expect(!panel.shows(agent: "Sleeper"))
        #expect(try panel.candidates(forAgent: "Sleeper A", type: "general-purpose") == [2])
        #expect(try panel.candidates(forAgent: "Sleeper C", type: "general-purpose") == [1, 2])
        #expect(try panel.candidates(forAgent: "Sleeper B", type: "Explore") == [])
    }

    @Test func screenWithoutPanelHasNoRows() {
        let screen = "──────\n❯ \n──────\n  Haiku | 5m\n  ⏵⏵ auto mode on (shift+tab to cycle)\n\n\n"
        let panel = AgentPanel(screen: screen)
        #expect(panel.rows.isEmpty)
        #expect(panel.showsMain)
        #expect(!panel.isFocused)
        #expect(panel.viewedTitle == nil)
    }

    @Test func matchesCutDescriptionsAndRefusesAmbiguousOnes() throws {
        let panel = AgentPanel(rows: [
            .init(label: "main", isViewed: true),
            .init(label: "general-purpose  waiting on 1 shell · Review the pairing fix in the…"),
            .init(label: "Explore  Sleeper"), .init(label: "Explore  Sleeper"),
        ])
        #expect(try panel.candidates(forAgent: "Review the pairing fix in the socket layer", type: "general-purpose") == [1])
        #expect(throws: ClaudeError.self) { try panel.candidates(forAgent: "Sleeper", type: "Explore") }
        let cut = AgentPanel(rows: [], viewedTitle: "Review the pairing fix in…")
        #expect(cut.shows(agent: "Review the pairing fix in the socket layer"))
        #expect(!cut.shows(agent: "Review the docs"))
    }

    @Test func sendsToTheSubagentAndReturnsToMain() async throws {
        let panel = SimulatedPanel(
            agents: [("general-purpose  Sleeper A  1m", "Sleeper A"), ("general-purpose  Sleeper B  2m", "Sleeper B")], shells: true
        )
        try await controller(panel).prompt("hi", pasting: ["/tmp/a.png"], toSubagent: subagent("Sleeper B"), on: AgentTarget(pane: "w1:p1"))
        let result = panel.snapshot
        #expect(result.sent == ["general-purpose  Sleeper B  2m: /tmp/a.png hi"])
        #expect(result.viewed == 0)
        #expect(result.focus == .prompt)
        #expect(!result.stopped)
        #expect(!result.recalledHistory)
    }

    @Test func reachesTheAgentWithoutLagAndWithoutShellsItem() async throws {
        let panel = SimulatedPanel(agents: [("Explore  Find callers  3s", "Find callers")], lag: 0)
        try await controller(panel).prompt("go", pasting: [], toSubagent: subagent("Find callers", type: "Explore"), on: AgentTarget(pane: "w1:p1"))
        #expect(panel.snapshot.sent == ["Explore  Find callers  3s: go"])
        #expect(panel.snapshot.viewed == 0)
        #expect(panel.snapshot.focus == .prompt)
    }

    /// A working row shows a summary of the current work instead of the description; only the prompt box title tells
    /// the agents apart.
    @Test func findsAWorkingAgentByTheTitleOfItsTranscript() async throws {
        let panel = SimulatedPanel(agents: [
            ("general-purpose  Running tests  1m", "Fix the parser"), ("general-purpose  Sleeping 600 seconds  2m", "Busy E"),
        ], shells: true)
        try await controller(panel).prompt("hi", pasting: [], toSubagent: subagent("Busy E"), on: AgentTarget(pane: "w1:p1"))
        let result = panel.snapshot
        #expect(result.sent == ["general-purpose  Sleeping 600 seconds  2m: hi"])
        #expect(result.viewed == 0)
        #expect(result.focus == .prompt)
        #expect(!result.stopped)
        #expect(!result.recalledHistory)
    }

    @Test func refusesAnUnlistedAgentOrAFilledPrompt() async throws {
        let target = AgentTarget(pane: "w1:p1")
        let unlisted = SimulatedPanel(agents: [("general-purpose  Sleeper A  1m", "Sleeper A")])
        await #expect(throws: ClaudeError.self) {
            try await controller(unlisted).prompt("hi", pasting: [], toSubagent: subagent("Sleeper C"), on: target)
        }
        #expect(unlisted.snapshot.sent.isEmpty)
        #expect(unlisted.snapshot.viewed == 0)
        #expect(unlisted.snapshot.focus == .prompt)
        let filled = SimulatedPanel(agents: [("general-purpose  Sleeper A  1m", "Sleeper A")], prompt: "draft")
        await #expect(throws: ClaudeError.self) {
            try await controller(filled).prompt("hi", pasting: [], toSubagent: subagent("Sleeper A"), on: target)
        }
        #expect(filled.snapshot.sent.isEmpty)
        #expect(!filled.snapshot.recalledHistory)
    }
}
