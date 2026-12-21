@testable import ClaudeKit
import Foundation
import HerdrKit
import Testing
import TestSupport

/// AttachedBackgroundSession (removable heuristic): tests of the heuristic; delete with it.
@Suite struct AttachedBackgroundSessionTests {
    static let pane = SessionStartTests.pane
    static let client = ClaudeSessionID(rawValue: "client")
    static let fork = ClaudeSessionID(rawValue: "fork")

    static func background(_ session: ClaudeSessionID, name: String, isWatched: Bool = true) -> AttachedBackgroundSessionProcess {
        AttachedBackgroundSessionProcess(session: session, isBackground: true, name: name, isWatched: isWatched)
    }

    static let processes = [
        AttachedBackgroundSessionProcess(session: client, isBackground: false, name: "probe-60", isAttachClient: true),
        background(fork, name: "Alpha single-word reply ⑂"),
        background("parked", name: "3365fd18", isWatched: false),
    ]

    /// Screen of an attach client, Claude Code 2.1.346.
    static func screen(title: String) -> String {
        """
        ⏺ alpha

        ──────────────────────────────────────────── \(title) ─
        ❯
        ───────────────────────────────────────────────────────────────────────
          Haiku 5.5 (low) | 0 | n/a
          ⏵⏵ auto mode on (shift+tab to cycle) · ← for agents
        """
    }

    struct Processes: AttachedBackgroundSessionProcessSource {
        var list: [AttachedBackgroundSessionProcess]
        func processes() -> [AttachedBackgroundSessionProcess] { list }
    }

    @Test func decodesProcessFiles() throws {
        let worker = try #require(AttachedBackgroundSessionProcess(file: Data(
            #"{"pid":33092,"sessionId":"fork","kind":"bg","name":"Fork ⑂","jobId":"cdc473a7","unwatched":true,"status":"idle"}"#.utf8
        )))
        #expect(worker == AttachedBackgroundSessionProcess(session: "fork", isBackground: true, name: "Fork ⑂", isWatched: false))
        let attachClient = try #require(AttachedBackgroundSessionProcess(file: Data(
            #"{"pid":34004,"sessionId":"client","kind":"interactive","name":"umbra-8e","parkedJobId":"cdc473a7"}"#.utf8
        )))
        #expect(attachClient.isAttachClient && !attachClient.isBackground && attachClient.isWatched)
        #expect(AttachedBackgroundSessionProcess(file: Data("{}".utf8)) == nil)
    }

    @Test func namesTheWatchedBackgroundSessionOfThePromptTitle() {
        func shown(_ title: String?, by session: ClaudeSessionID = Self.client, _ list: [AttachedBackgroundSessionProcess] = Self.processes) -> ClaudeSessionID? {
            if case let .session(id) = AttachedBackgroundSession.match(shownBy: session, processes: list, promptTitle: title) { return id }
            return nil
        }
        #expect(shown("Alpha single-word reply ⑂") == Self.fork)
        #expect(shown("Alpha single-wo…") == Self.fork)
        // Agent view, the title of a subagent, an unwatched session and a session that is no attach client.
        #expect(shown(nil) == nil)
        #expect(shown("Sleeper B") == nil)
        #expect(shown("3365fd18") == nil)
        #expect(shown("Alpha single-word reply ⑂", by: Self.fork) == nil)
        #expect(shown("Alpha single-word reply ⑂", Self.processes + [Self.background("twin", name: "Alpha single-word reply ⑂")]) == nil)
    }

    @Test func readsThePromptTitleOfTheScreen() {
        #expect(AttachedBackgroundSession.promptTitle(screen: Self.screen(title: "Alpha ⑂")) == "Alpha ⑂")
        #expect(AttachedBackgroundSession.promptTitle(screen: Self.screen(title: "─")) == nil)
        #expect(AttachedBackgroundSession.promptTitle(screen: "% claude attach 68c4f3c1") == nil)

        // Screens of Claude Code 2.1.346 at 50 columns: the cut name has no leading rule.
        let cut = " Investigate flaky upload retries across region… ─"
        let rule = String(repeating: "─", count: 50)
        let footer = "  Haiku 5.5 (low) | 46.2k\n  ⏵⏵ auto mode on (shift+tab to cycle)"
        #expect(AttachedBackgroundSession.promptTitle(screen: "\(cut)\n❯\u{00A0}\n\(rule)\n\(footer)")
            == "Investigate flaky upload retries across region…")
        // A draft of several lines, one of them shaped like a border.
        let draft = "❯ first line\n  ─ dash line ─\n  third\n  fourth\n"
        #expect(AttachedBackgroundSession.promptTitle(screen: "\(cut)\n\(draft)\n\(rule)\n\(footer)")
            == "Investigate flaky upload retries across region…")
        // A terminal too short for the prompt box: the prompt line is scrolled out.
        #expect(AttachedBackgroundSession.promptTitle(screen: "─── ↑ 2 more  Investigate flaky upload retries … ─\n  third") == nil)
    }

    @Test func reportsTheShownSessionOnceAndFollowsTheScreen() async throws {
        let transport = FakeHerdrTransport()
        let screens = FakePaneScreenReader(text: Self.screen(title: "Alpha single-word reply ⑂"))
        let other = ClaudeSessionID(rawValue: "other")
        let follower = AttachedBackgroundSessionFollower(
            processes: Processes(list: Self.processes + [Self.background(other, name: "Other")]), screens: screens, herdr: transport
        )
        func reports() -> [String?] {
            transport.requests.filter { $0.method == "pane.report_agent_session" }.map { $0.params["agent_session_id"]?.stringValue }
        }
        #expect(await follower.check(SessionStartTests.snapshot(session: Self.client).agents))
        #expect(reports() == ["fork"])
        #expect(transport.requests.last?.params["pane_id"]?.stringValue == Self.pane.rawValue)
        // Herdr ignores a report that replaces the session of a pane without a start source.
        #expect(transport.requests.last?.params["session_start_source"]?.stringValue == "resume")

        // Herdr shows the report: nothing further, until the screen names another background session.
        #expect(await !follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        screens.setText(Self.screen(title: "Other"))
        #expect(await follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        #expect(reports() == ["fork", "other"])
        #expect(follower.problem(of: Self.pane) == nil)

        // A session the follower did not report (new Claude Code process, no attach client) ends the report.
        #expect(await !follower.check(SessionStartTests.snapshot(session: "fresh").agents))
        #expect(reports().count == 2)
    }

    @Test func namesThePaneWhoseSessionStaysUnknown() async throws {
        let transport = FakeHerdrTransport()
        let screens = FakePaneScreenReader(text: Self.screen(title: "Gamma"))
        let twin = ClaudeSessionID(rawValue: "twin")
        let follower = AttachedBackgroundSessionFollower(
            processes: Processes(list: Self.processes + [Self.background(twin, name: "Twin"), Self.background(ClaudeSessionID(rawValue: "twin2"), name: "Twin")]),
            screens: screens, herdr: transport
        )
        let client = SessionStartTests.snapshot(session: Self.client).agents

        // The title names no watched background session: a problem from the second check on, no report.
        #expect(await !follower.check(client))
        #expect(follower.problem(of: Self.pane) == nil)
        #expect(await !follower.check(client))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.candidates(title: "Gamma", count: 0).message)
        screens.setText(Self.screen(title: "Twin"))
        #expect(await !follower.check(client))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.candidates(title: "Twin", count: 2).message)
        screens.setText("no prompt box")
        #expect(await !follower.check(client))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.noTitle.message)
        #expect(transport.requests.allSatisfy { $0.method != "pane.report_agent_session" })

        // Herdr answers the reports and keeps the session of the attach client: a problem after two reports, no
        // further report after `maxReports`.
        screens.setText(Self.screen(title: "Alpha single-word reply ⑂"))
        #expect(await follower.check(client))
        #expect(follower.problem(of: Self.pane) == nil)
        #expect(await follower.check(client))
        #expect(await follower.check(client))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.reportIgnored.message)
        #expect(await !follower.check(client))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.reportIgnored.message)
        #expect(transport.requests.count { $0.method == "pane.report_agent_session" } == AttachedBackgroundSessionFollower.maxReports)

        // Herdr shows the session: the problem ends, and a screen without title keeps the session.
        screens.setText("no prompt box")
        #expect(await !follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        #expect(await !follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        #expect(follower.problem(of: Self.pane) == nil)

        // The title names several sessions: the pane shows one of them, so the kept session may be wrong.
        screens.setText(Self.screen(title: "Twin"))
        #expect(await !follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        #expect(follower.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.candidates(title: "Twin", count: 2).message)
    }

    @Test func namesThePaneHerdrGivesNoScreenOrNoAnswerFor() async throws {
        struct NoScreen: PaneScreenReader {
            func visibleText(of pane: PaneID, lines: Int) async throws -> String { throw HerdrError.transport("closed") }
        }
        let client = SessionStartTests.snapshot(session: Self.client).agents
        let blind = AttachedBackgroundSessionFollower(processes: Processes(list: Self.processes), screens: NoScreen(), herdr: FakeHerdrTransport())
        #expect(await !blind.check(client))
        #expect(blind.problem(of: Self.pane) == nil)
        #expect(await !blind.check(client))
        #expect(blind.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.screenUnreadable.message)

        let transport = FakeHerdrTransport()
        transport.setHandler { _ in throw HerdrError.transport("closed") }
        let unheard = AttachedBackgroundSessionFollower(
            processes: Processes(list: Self.processes), screens: FakePaneScreenReader(text: Self.screen(title: "Alpha single-word reply ⑂")),
            herdr: transport
        )
        #expect(await !unheard.check(client))
        #expect(unheard.problem(of: Self.pane) == nil)
        #expect(await !unheard.check(client))
        #expect(unheard.problem(of: Self.pane) == AttachedBackgroundSession.Unknown.reportFailed.message)
    }

    @Test func reportsAgainAfterABackgroundSessionReplacedTheSessionOfThePane() async throws {
        let transport = FakeHerdrTransport()
        let follower = AttachedBackgroundSessionFollower(
            processes: Processes(list: Self.processes), screens: FakePaneScreenReader(text: Self.screen(title: "Alpha single-word reply ⑂")),
            herdr: transport
        )
        #expect(await follower.check(SessionStartTests.snapshot(session: Self.client).agents))
        #expect(await !follower.check(SessionStartTests.snapshot(session: Self.fork).agents))
        // A hook of the background session `parked` reported with the environment of the daemon.
        #expect(await follower.check(SessionStartTests.snapshot(session: "parked").agents))
        #expect(transport.requests.last?.params["agent_session_id"]?.stringValue == "fork")
    }

    @Test func readsProcessFilesOfLiveProcesses() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "abs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = #"{"sessionId":"live","kind":"interactive","parkedJobId":"j1"}"#
        try Data(live.utf8).write(to: directory.appending(path: "\(getpid()).json"))
        try Data(#"{"sessionId":"zero"}"#.utf8).write(to: directory.appending(path: "0.json"))
        try Data("{".utf8).write(to: directory.appending(path: "\(getppid()).json"))
        try Data(live.utf8).write(to: directory.appending(path: "notes.txt"))
        let found = AttachedBackgroundSessionProcessFiles(directory: directory).processes()
        #expect(found == [AttachedBackgroundSessionProcess(session: "live", isBackground: false, isAttachClient: true)])
        #expect(AttachedBackgroundSessionProcessFiles(directory: directory.appending(path: "missing")).processes().isEmpty)
    }

    @Test @MainActor func integrationGivesAnUnknownPaneNoSessionAndTheReason() async throws {
        let follower = AttachedBackgroundSessionFollower(
            processes: Processes(list: Self.processes), screens: FakePaneScreenReader(text: "no prompt box"), herdr: FakeHerdrTransport()
        )
        let integration = ClaudeIntegration.fake(store: FakeHerdrSessionStore(), attachedBackgroundSessions: follower)
        let agent = try #require(SessionStartTests.snapshot(session: Self.client).agents.first)
        #expect(integration.sessionID(of: agent) != nil)
        #expect(integration.sessionProblem(of: agent) == nil)
        _ = await follower.check([agent])
        _ = await follower.check([agent])
        #expect(integration.sessionID(of: agent) == nil)
        #expect(integration.sessionProblem(of: agent)?.message == AttachedBackgroundSession.Unknown.noTitle.message)
    }
}
