import Foundation
import HerdrKit
import KeymapKit
import ShellKit
import Testing

/// Workspace w1 "app": tab t1 "main" (p1 "Fix parser", p2 shell), tab t2 "docs" (p3 "Write guide").
/// Workspace w2 "infra": tab t3 "ops" (p4 "Deploy app").
private let snapshot: SessionSnapshot = {
    func pane(_ id: String, _ tab: String, label: String?) -> Pane {
        let workspace = String(id.prefix(2))
        return Pane(
            id: PaneID(rawValue: id), terminalID: TerminalID(rawValue: "term_\(id)"),
            workspaceID: WorkspaceID(rawValue: workspace), tabID: TabID(rawValue: "\(workspace):\(tab)"),
            label: label, cwd: "/src/\(id)"
        )
    }
    return SessionSnapshot(
        workspaces: [
            Workspace(id: "w1", number: 1, label: "app", activeTabID: "w1:t2"),
            Workspace(id: "w2", number: 2, label: "infra", activeTabID: "w2:t3"),
        ],
        tabs: [
            Tab(id: "w1:t1", workspaceID: "w1", number: 1, label: "main"),
            Tab(id: "w1:t2", workspaceID: "w1", number: 2, label: "docs"),
            Tab(id: "w2:t3", workspaceID: "w2", number: 1, label: "ops"),
        ],
        panes: [
            pane("w1:p1", "t1", label: "Fix parser"), pane("w1:p2", "t1", label: nil),
            pane("w1:p3", "t2", label: "Write guide"), pane("w2:p4", "t3", label: "Deploy app"),
        ]
    )
}()

private let p1 = PaneID(rawValue: "w1:p1"), p2 = PaneID(rawValue: "w1:p2")
private let p3 = PaneID(rawValue: "w1:p3"), p4 = PaneID(rawValue: "w2:p4")
private let w1 = WorkspaceID(rawValue: "w1"), w2 = WorkspaceID(rawValue: "w2")

private func context(
    activities: [PaneID: PaneActivity] = [:], recent: [PaneID] = []
) -> CommandBarContext {
    CommandBarContext(navigator: SessionNavigator(snapshot, agents: AgentSupport(chatKinds: ["claude"])), activities: activities, recent: recent)
}

private func bar(_ purpose: CommandBar.Purpose = .switchFocused, current: PaneID? = p1) -> CommandBar {
    CommandBar(target: UUID(), purpose: purpose, home: w1, current: current)
}

@Suite struct CommandBarTests {
    @Test func flockPathsTakePriorityWithoutTurningSearchIntoAName() {
        var bar = bar()
        let flock = CommandBarContext(navigator: context().navigator, activities: [:], recent: [], isFlock: true)
        for query in ["/", "~/Code", "~", ".", "..", "./app", "../app"] {
            bar.setQuery(query)
            #expect(bar.items(in: flock) == [.newWorkspace(label: nil)])
            #expect(bar.handle(.enter, in: flock) == .perform(.newWorkspace(label: nil)))
            #expect(!bar.isWorkspacePath(in: context()))
        }
        for query in ["app", ".env", "~user", "repo/branch"] {
            bar.setQuery(query)
            #expect(!bar.isWorkspacePath(in: flock))
            #expect(bar.items(in: flock).last == .newWorkspace(label: nil))
        }
    }

    @Test func cycleDismissAndAcceptDirectory() {
        var bar = bar()
        let flock = CommandBarContext(navigator: context().navigator, activities: [:], recent: [], isFlock: true)
        bar.setQuery("../a")
        let paths = ["../app/", "../agent/"]
        bar.setSuggestions(paths)
        #expect(bar.handle(.tab, in: flock) == .handled)
        #expect(bar.matches?.path == paths.last)
        #expect(bar.handle(.backtab, in: flock) == .handled)
        #expect(bar.matches?.path == paths.first)
        #expect(bar.handle(.escape, in: flock) == .handled)
        #expect(bar.matches == nil)
        #expect(bar.query == "../a")
        bar.setSuggestions(paths)
        #expect(bar.handle(.accept, in: flock) == .handled)
        #expect(bar.query == "../app/")
        #expect(bar.matches == nil)
        #expect(bar.handle(.escape, in: flock) == .dismiss)
    }

    @Test func emptyWorkspaceBecomesTheBaseForRelativePaths() {
        var state = snapshot
        state.workspaces.append(Workspace(id: "empty", number: 3, label: "empty", activeTabID: ""))
        let nav = SessionNavigator(state, agents: AgentSupport(chatKinds: []))
        let flock = CommandBarContext(navigator: nav, activities: [:], recent: [], isFlock: true)
        var picker = bar()
        picker.setQuery("empty")
        #expect(picker.handle(.enter, in: flock) == .perform(.showWorkspace("empty", inNewSplit: false)))
        #expect(picker.handle(.commandEnter, in: flock) == .perform(.showWorkspace("empty", inNewSplit: true)))
        var layout = SplitLayout()
        layout.showLanding("empty")
        picker.setQuery("./src")
        picker.setSuggestions(["./src/"])
        picker.retarget(to: layout.focusedSplit, in: flock)
        #expect(picker.matches == nil)
        #expect(picker.home == "empty")
        layout.showDraft("w2")
        picker.setSuggestions(["./src/"])
        picker.retarget(to: layout.focusedSplit, in: flock)
        #expect(picker.matches == nil)
        #expect(picker.home == "w2")
    }

    @Test func emptyQueryListsAttentionRecentAndCreate() {
        let context = context(
            activities: [p1: .waitingOnUser, p2: .done, p3: .waitingOnUser, p4: .working], recent: [p1, p4, p2, p3]
        )
        let sections = bar().sections(in: context)
        #expect(sections.map(\.kind) == [.attention, .recent, .create])
        // Waiting before done; the current pane is in neither attention nor recent.
        #expect(sections[0].items == [.pane(p3), .pane(p2)])
        #expect(sections[1].items == [.pane(p4)])
        #expect(sections[2].items == [.newTab(w1), .newWorkspace(label: nil)])
    }

    @Test func switcherFreezesRecencyUntilCommitAndWraps() throws {
        var history = RecentPanes(capacity: .max)
        for id in [p3, p2, p4, p1] { history.shown(id) }
        let open = [p1, p2, p3]
        var cycle = try #require(SessionSwitcher(open: open, recent: history.panes, current: p1, offset: 1))
        #expect(cycle.order == [p1, p2, p3])
        #expect(cycle.selection == p2)
        cycle.advance(by: 1)
        #expect(cycle.selection == p3)
        cycle.advance(by: 1)
        #expect(cycle.selection == p1)
        cycle.advance(by: -1)
        #expect(cycle.selection == p3)
        history.retain(Set(open))
        #expect(history.panes == [p1, p2, p3])
        history.shown(cycle.selection)
        #expect(SessionSwitcher(open: open, recent: history.panes, current: p3, offset: 1)?.selection == p1)
    }

    @Test func switcherDigitsStayWithFirstNineMatchesOnHover() throws {
        let open = (1...12).map { PaneID(rawValue: "pane-\($0)") }
        var cycle = try #require(SessionSwitcher(open: open, recent: [open[4], open[3]], current: open[0], offset: 1))
        #expect(cycle.target(forDigit: 2) == open[4])
        #expect(cycle.target(forDigit: 9) == open[8])
        cycle.select(open[8])
        #expect(cycle.target(forDigit: 0) == nil)
        #expect(cycle.target(forDigit: 10) == nil)
        #expect(cycle.selection == open[8])
        #expect(cycle.target(forDigit: 1) == open[0])
        #expect(cycle.target(forDigit: 2) == open[4])
        #expect(cycle.target(forDigit: 9) == open[8])
        cycle.select(open[11])
        #expect(cycle.selection == open[11])
        #expect(cycle.digit(for: open[11]) == nil)
        cycle.advance(by: 1)
        #expect(cycle.selection == open[0])
        #expect(cycle.target(forDigit: 1) == open[0])
    }

    @Test func switcherFiltersLikeCommandBarWithRecentTiesAndNumberedResults() throws {
        let nav = context().navigator
        var cycle = try #require(SessionSwitcher(open: [p1, p2, p3, p4], recent: [p3, p2], current: p1, offset: 1))
        #expect(cycle.query == nil)
        cycle.filter("APP", in: nav)
        #expect(cycle.matches == [p4, p1, p3, p2])
        #expect(cycle.digit(for: p3) == 3)
        #expect(cycle.target(forDigit: 3) == p3)
        cycle.advance(by: -1)
        #expect(cycle.selection == p2)
        cycle.filter("infra", in: nav)
        cycle.select(p2)
        #expect(cycle.selection == p4)
        cycle.filter("not present", in: nav)
        cycle.select(p1)
        cycle.advance(by: 1)
        #expect(cycle.selection == nil)
        #expect(cycle.target(forDigit: 1) == nil)
        cycle.filter("párser", in: nav)
        #expect(cycle.matches == [p1])
        cycle.filter("", in: nav)
        #expect(cycle.query == "")
        #expect(cycle.matches == cycle.order)
        #expect(cycle.selection == p3)
    }

    @Test func switcherHandlesEmptySplitsAndUnvisitedSessions() {
        #expect(SessionSwitcher(open: [], recent: [p2], current: nil, offset: 1) == nil)
        #expect(SessionSwitcher(open: [p1], recent: [], current: p1, offset: 1) == nil)
        let open = [p1, p2, p3]
        let cycle = SessionSwitcher(open: open, recent: [p2], current: nil, offset: 1)
        #expect(cycle?.order == [p2, p1, p3])
        #expect(cycle?.selection == p2)
        #expect(SessionSwitcher(open: open, recent: [p1], current: p1, offset: -1)?.selection == p3)
    }

    @Test func recentKeepsLimitAndSkipsClosedPanes() {
        var recent = RecentPanes()
        for pane in [p1, p2, p3, p1] { recent.shown(pane) }
        #expect(recent.panes == [p1, p3, p2])
        for index in 0 ..< 30 { recent.shown(PaneID(rawValue: "x:\(index)")) }
        #expect(recent.panes.count == RecentPanes.limit)

        let gone = PaneID(rawValue: "w9:p9")
        let items = bar(current: nil).sections(in: context(recent: [gone, p2])).first?.items
        #expect(items == [.pane(p2)])
    }

    @Test func typedQueryRanksPanesThenWorkspacesThenCreate() {
        var bar = bar()
        bar.setQuery("app")
        let sections = bar.sections(in: context())
        #expect(sections.map(\.kind) == [.panes, .workspaces, .create])
        // "Deploy app" matches its title by word prefix; panes of workspace "app" match by label only.
        #expect(sections[0].items == [.pane(p4), .pane(p1), .pane(p2), .pane(p3)])
        #expect(sections[1].items == [.workspace(w1)])
        #expect(sections[2].items == [.newTab(w1), .newWorkspace(label: "app")])
        #expect(bar.selection(in: context()) == .pane(p4))
    }

    @Test func rankPrefersPrefixThenWordPrefixThenSubstring() {
        #expect(CommandBar.rank("Parser fix", query: "par") == 0)
        #expect(CommandBar.rank("Fix parser", query: "PAR") == 1)
        #expect(CommandBar.rank("Fix-parser", query: "par") == 1)
        #expect(CommandBar.rank("Comparer", query: "par") == 2)
        #expect(CommandBar.rank("Résumé", query: "resume") == 0)
        #expect(CommandBar.rank("Fix", query: "par") == nil)
        let text = "spare parts"
        #expect(CommandBar.matchRange(in: text, query: "par").map { String(text[$0.lowerBound...]) } == "parts")
    }

    @Test func noMatchLeavesOnlyCreateRows() {
        var bar = bar()
        bar.setQuery("zzz")
        #expect(bar.sections(in: context()).map(\.kind) == [.create])
        #expect(bar.selection(in: context()) == .newTab(w1))
    }

    @Test func arrowsMoveSelectionAndClamp() {
        var bar = bar(current: nil)
        let context = context()
        #expect(bar.selection(in: context) == .newTab(w1))
        #expect(bar.handle(.up, in: context) == .handled)
        #expect(bar.selection(in: context) == .newTab(w1))
        _ = bar.handle(.down, in: context)
        _ = bar.handle(.down, in: context)
        #expect(bar.selection(in: context) == .newWorkspace(label: nil))
        bar.setQuery("x")
        #expect(bar.selection(in: context) != .newWorkspace(label: nil))
    }

    @Test func enterShowsPaneAndCommandEnterSplitsOnlyWhenSwitching() {
        var switching = bar()
        switching.setQuery("guide")
        #expect(switching.handle(.enter, in: context()) == .perform(.show(p3, inNewSplit: false)))
        #expect(switching.handle(.commandEnter, in: context()) == .perform(.show(p3, inNewSplit: true)))

        var filling = bar(.fillNewSplit, current: nil)
        filling.setQuery("guide")
        #expect(filling.handle(.commandEnter, in: context()) == .perform(.show(p3, inNewSplit: false)))
    }

    @Test func enterOnEmptyWorkspaceExpandsWithoutSwitchingSessions() {
        var session = snapshot
        session.workspaces.append(Workspace(id: "w3", number: 3, label: "empty", activeTabID: ""))
        let navigator = SessionNavigator(session, agents: AgentSupport(chatKinds: ["claude"]))
        let context = CommandBarContext(navigator: navigator, activities: [:], recent: [])
        var bar = bar()
        bar.setQuery("empty")
        #expect(bar.handle(.enter, in: context) == .perform(.expandWorkspace("w3")))
        #expect(bar.action(for: .workspace("missing"), in: context) == nil)
    }

    @Test func enterOnWorkspaceShowsRepresentativePaneAndCreateRowsCreate() {
        var bar = bar()
        bar.setQuery("infra")
        bar.select(.workspace(w2))
        #expect(bar.handle(.enter, in: context()) == .perform(.show(p4, inNewSplit: false)))
        bar.select(.newWorkspace(label: "infra"))
        #expect(bar.handle(.enter, in: context()) == .perform(.newWorkspace(label: "infra")))
        bar.select(.newTab(w1))
        #expect(bar.handle(.enter, in: context()) == .perform(.newTab(w1)))
        #expect(bar.handle(.escape, in: context()) == .dismiss)
    }

    @Test func tabScopesToWorkspaceAndBackspaceRemovesScope() {
        var bar = bar()
        bar.setQuery("deploy")
        #expect(bar.handle(.tab, in: context()) == .handled)
        #expect(bar.scope == w2)
        #expect(bar.query.isEmpty)
        let sections = bar.sections(in: context())
        #expect(sections.map(\.kind) == [.create, .panes])
        #expect(sections.flatMap(\.items) == [.newTab(w2), .pane(p4)])
        #expect(bar.selection(in: context()) == .newTab(w2))
        #expect(bar.handle(.enter, in: context()) == .perform(.newTab(w2)))

        bar.setQuery("x")
        #expect(bar.handle(.backspace, in: context()) == .passOn)
        bar.setQuery("")
        #expect(bar.handle(.backspace, in: context()) == .handled)
        #expect(bar.scope == nil)
        #expect(bar.handle(.backspace, in: context()) == .passOn)
    }

    @Test func scopedQueryFiltersPanesOfScope() {
        var bar = bar()
        bar.setQuery("app")
        bar.select(.workspace(w1))
        _ = bar.handle(.tab, in: context())
        bar.setQuery("guide")
        #expect(bar.items(in: context()) == [.newTab(w1), .pane(p3)])
        #expect(bar.selection(in: context()) == .pane(p3))
    }

    @Test func scopeOfClosedWorkspaceActsAsNoScope() {
        var bar = bar()
        bar.setScope(WorkspaceID(rawValue: "w9"))
        #expect(bar.activeScope(in: context()) == nil)
        #expect(bar.sections(in: context()).last?.kind == .create)
    }

    @Test func keysMapFromChords() {
        #expect(CommandBarKey(KeyChord(.enter, modifiers: .cmd)) == .commandEnter)
        #expect(CommandBarKey(KeyChord(.character("n"), modifiers: .ctrl)) == .down)
        #expect(CommandBarKey(KeyChord(.tab, modifiers: .shift)) == nil)
        #expect(CommandBarKey(KeyChord(.character("a"))) == nil)
    }

    @Test func fillingPickReplacesEmptySplitAndDismissClosesIt() {
        var layout = SplitLayout(pane: p1)
        layout.addSplit(showing: nil)
        let filling = CommandBar(target: layout.focused, purpose: .fillNewSplit, home: w1, current: nil)

        var picked = layout
        filling.show(p3, inNewSplit: false, in: &picked)
        #expect(picked.splits.map(\.pane) == [p1, p3])

        // A pane already on screen also fills the new split, which then controls the pane.
        var shown = layout
        filling.show(p1, inNewSplit: false, in: &shown)
        #expect(shown.splits.map(\.pane) == [p1, p1])
        #expect(shown.controllingSplit(of: p1)?.id == shown.splits[1].id)

        var dismissed = layout
        filling.dismiss(in: &dismissed)
        #expect(dismissed.splits.map(\.pane) == [p1])
    }

    @Test func switchingPickReplacesTargetOrAddsSplit() {
        var layout = SplitLayout(columns: [(p1, .chat), (p2, .chat)])
        let target = layout.splits[0].id
        layout.cycleFocus(by: 1)
        let switching = CommandBar(target: target, purpose: .switchFocused, home: w1, current: p1)

        var replaced = layout
        switching.show(p3, inNewSplit: false, in: &replaced)
        #expect(replaced.splits.map(\.pane) == [p3, p2])
        #expect(replaced.focusedSplit.pane == p3)

        var split = layout
        switching.show(p4, inNewSplit: true, in: &split)
        #expect(split.splits.map(\.pane) == [p1, p4, p2])

        var dismissed = layout
        switching.dismiss(in: &dismissed)
        #expect(dismissed == layout)
    }

    @Test func retargetKeepsQueryScopeAndSelection() {
        let layout = SplitLayout(columns: [(p1, .chat), (p4, .chat)])
        var bar = CommandBar(target: layout.splits[0].id, purpose: .switchFocused, home: w1, current: p1)
        bar.setQuery("app")
        bar.select(.pane(p3))
        bar.retarget(to: layout.splits[1], in: context())
        #expect(bar.target == layout.splits[1].id)
        #expect(bar.query == "app")
        #expect(bar.selection(in: context()) == .pane(p3))
        // The create row follows the workspace of the new target.
        bar.setQuery("")
        #expect(bar.sections(in: context()).last?.items == [.newTab(w2), .newWorkspace(label: nil)])

        bar.setScope(w1)
        bar.retarget(to: layout.splits[0], in: context())
        #expect(bar.activeScope(in: context()) == w1)
    }

    @Test func retargetListsPreviousPaneAndHidesNewOne() {
        let layout = SplitLayout(columns: [(p1, .chat), (p4, .chat)])
        var bar = CommandBar(target: layout.splits[0].id, purpose: .switchFocused, home: w1, current: p1)
        bar.retarget(to: layout.splits[1], in: context())
        let recent = bar.sections(in: context(recent: [p4, p1])).first { $0.kind == .recent }?.items
        #expect(recent == [.pane(p1)])
    }

    @Test func retargetAwayKeepsNewSplitAndEmptyTargetTakesPick() {
        var layout = SplitLayout(pane: p1)
        layout.addSplit(showing: nil)
        var bar = CommandBar(target: layout.focused, purpose: .fillNewSplit, home: w1, current: nil)
        bar.retarget(to: layout.splits[0], in: context())
        var dismissed = layout
        bar.dismiss(in: &dismissed)
        #expect(dismissed.splits.map(\.pane) == [p1, nil])

        // Back on the empty split: ⌘↩ fills the split instead of adding one, and the create row keeps the workspace.
        bar.retarget(to: layout.splits[1], in: context())
        #expect(!bar.opensNewSplit)
        #expect(bar.handle(.commandEnter, in: context(recent: [p2])) == .perform(.show(p2, inNewSplit: false)))
        #expect(bar.sections(in: context()).last?.items.first == .newTab(w1))
        bar.dismiss(in: &dismissed)
        #expect(dismissed.splits.count == 2)
    }

    @Test func quickSwitchOwnsCommandP() {
        let bindings = ShellKeyBindings(keymap: .herdrDefaults)
        #expect(bindings.menuKeyEquivalent(for: .quickSwitch)?.description == "⌘P")
    }
}

@Suite struct MessagePickerTests {
    private let flock = CommandBarContext(navigator: context().navigator, activities: [:], recent: [], isFlock: true)
    private let hit = MessageHit(sessionID: "s", workspaceID: "w1", title: "Chat", workspace: "app", provider: "Claude",
                                 archived: true, itemID: "m", date: nil, excerpt: "parser", needle: "parser", count: 1)

    @Test func previewsKeepSelectionAndRejectLateResults() throws {
        var picker = bar()
        picker.setQuery("parser")
        #expect(picker.messageRequest(in: context()) == nil)
        let request = try #require(picker.messageRequest(in: flock))
        #expect(request.limit == 2)
        picker.select(.allMessages)
        picker.receiveMessages([hit], for: request, in: flock)
        #expect(picker.selection(in: flock) == .allMessages)
        #expect(picker.handle(.up, in: flock) == .handled)
        #expect(picker.handle(.commandEnter, in: flock) == .perform(.showMessage("s", inNewSplit: true)))
        picker.setQuery("unrelated")
        picker.receiveMessages([hit], for: request, in: flock)
        #expect(picker.hits.isEmpty)
    }

    @Test func messagesKeepScopeAndTreatPathsAsText() throws {
        var picker = bar()
        picker.setQuery("/src")
        #expect(picker.messageRequest(in: flock) == nil)
        picker.setMode(.messages)
        #expect(picker.messageRequest(in: flock)?.query == "/src")
        picker.setScope(w1)
        picker.setQuery("parser")
        let request = try #require(picker.messageRequest(in: flock))
        #expect(request.workspace == w1.rawValue)
        picker.receiveMessages([hit], for: request, in: flock)
        #expect(picker.items(in: flock) == [.message("s")])
        #expect(picker.handle(.escape, in: flock) == .handled)
        #expect(picker.query == "parser")
        #expect(picker.scope == w1)
        #expect(picker.handle(.escape, in: flock) == .dismiss)
    }
}

@Suite struct CommandPaletteTests {
    private func command(_ id: String, _ title: String, _ group: String = "Windows") -> PaletteCommand {
        PaletteCommand(id: id, title: title, group: group)
    }

    private func palette(_ commands: [PaletteCommand], recent: [String] = []) -> (CommandBar, CommandBarContext) {
        var bar = bar()
        bar.setMode(.commands)
        return (bar, CommandBarContext(
            navigator: context().navigator, activities: [:], recent: [p2], isFlock: true, commands: commands, recentCommands: recent
        ))
    }

    @Test func emptyQueryListsRecentCommandsFirstAndSkipsUnknownOnes() {
        let a = command("a", "New Split"), b = command("b", "Zoom Split")
        let (bar, context) = palette([a, b], recent: ["gone", "b"])
        let sections = bar.sections(in: context)
        #expect(sections.map(\.kind) == [.recentCommands, .commands])
        #expect(sections.map(\.items) == [[.command(b)], [.command(a)]])
    }

    @Test func unavailableCommandsComeLastAndDoNotRun() {
        let blocked = PaletteCommand(id: "session", title: "New Session", group: "Sessions", unavailable: "No workspace selected")
        let split = command("split", "New Split")
        var (bar, context) = palette([blocked, split], recent: ["session"])
        #expect(bar.sections(in: context).map(\.kind) == [.commands, .unavailableCommands])
        bar.setQuery("new")
        #expect(bar.items(in: context) == [.command(split), .command(blocked)])
        #expect(bar.selection(in: context) == .command(split))
        #expect(bar.handle(.down, in: context) == .handled)
        #expect(bar.selection(in: context) == .command(blocked))
        #expect(bar.handle(.enter, in: context) == .handled)
    }

    @Test func queryRanksTitlesThenWordsAcrossGroupAndTitle() {
        let rename = command("rename", "Rename Session", "Sessions"), new = command("new", "New Split")
        let renew = command("renew", "Renew"), next = command("next", "Next Agent", "Sessions")
        var (bar, context) = palette([renew, rename, new, next])
        bar.setQuery("new")
        #expect(bar.items(in: context) == [.command(new), .command(renew)])
        bar.setQuery("agent sess")
        #expect(bar.items(in: context) == [.command(next)])
        #expect(bar.handle(.enter, in: context) == .perform(.run("next")))
        bar.setQuery("/tmp")
        #expect(bar.items(in: context).isEmpty)
        #expect(bar.messageRequest(in: context) == nil)
        #expect(bar.handle(.enter, in: context) == .handled)
    }

    @Test func selectedCommandKeepsTheSelectionWhenItBecomesUnavailable() {
        let close = command("close", "Close Split"), interrupt = command("interrupt", "Interrupt", "Claude")
        var (bar, context) = palette([close, interrupt])
        bar.select(.command(interrupt))
        let idle = PaletteCommand(id: "interrupt", title: "Interrupt", group: "Claude", unavailable: "Agent is idle")
        (_, context) = palette([close, idle])
        #expect(bar.selection(in: context) == .command(idle))
        #expect(bar.handle(.enter, in: context) == .handled)
    }

    @Test func angleBracketOpensCommandsOnlyAtTheStart() {
        var bar = bar()
        #expect(bar.opensCommands(typing: ">"))
        #expect(!bar.opensCommands(typing: "a"))
        bar.setQuery("a")
        #expect(!bar.opensCommands(typing: ">"))
        bar.setMode(.commands)
        #expect(!bar.opensCommands(typing: ">"))
    }

    @Test func keywordsMatchWordStartsAfterTitles() {
        let fonts = PaletteCommand(id: "fonts", title: "Appearance › Fonts", group: "Settings", keywords: "body code size")
        let resize = command("size", "Size Split")
        var (bar, context) = palette([fonts, resize])
        bar.setQuery("size")
        #expect(bar.items(in: context) == [.command(resize), .command(fonts)])
        bar.setQuery("settings code")
        #expect(bar.items(in: context) == [.command(fonts)])
        bar.setQuery("ize")
        #expect(bar.items(in: context) == [.command(resize)])
    }

    @Test func backspaceInEmptyQueryReturnsToQuickOpen() {
        var (bar, context) = palette([command("a", "New Split")])
        bar.setQuery("x")
        #expect(bar.handle(.backspace, in: context) == .passOn)
        bar.setQuery("")
        #expect(bar.handle(.backspace, in: context) == .handled)
        #expect(bar.mode == .quickOpen)
        #expect(bar.items(in: context).contains(.pane(p2)))
    }

    @Test func modeSwitchDropsTheQueryOnlyAroundCommands() {
        var bar = bar()
        bar.setQuery("app")
        bar.setMode(.messages)
        #expect(bar.query == "app")
        bar.setMode(.commands)
        #expect(bar.query.isEmpty)
    }

    @Test(arguments: [true, false]) func catalogHasUniqueIDsAndNoNumberedTargets(native: Bool) {
        let all = ShellPaletteCommand.all(nativeSessions: native)
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(!all.contains { $0.command == .commandPalette || $0.command == .selectWorkspaceIndex(1) })
        #expect(all.contains { $0.command == .quickSwitch })
    }

    @Test func recentCommandsMoveToTheFrontWithoutDuplicates() {
        #expect(RecentCommands.adding("b", to: ["a", "b", "c"]) == ["b", "a", "c"])
        #expect(RecentCommands.adding("z", to: ["a", "b", "c", "d", "e"]) == ["z", "a", "b", "c", "d"])
    }
}
