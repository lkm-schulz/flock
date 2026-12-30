@testable import FlockKit
import Foundation
import ShellKit
import Testing

@Suite struct RecentBrowserTests {
    private let now = Date(timeIntervalSince1970: 10 * 86_400)

    private var catalog: Catalog {
        func session(_ id: String, _ name: String, _ provider: String?, archived: Bool, notes: String? = nil, at date: Date? = nil) -> Catalog.Session {
            .init(id: id, name: name, directory: "/tmp/\(name)", provider: provider, terminalID: "", status: "done", archived: archived, notes: notes, archivedAt: date)
        }
        var catalog = Catalog()
        catalog.workspaces = [
            .init(id: "Flock/one", name: "One", sessions: [session("Flock/a", "Fix", "codex", archived: true, notes: "Regression", at: now.addingTimeInterval(-60))],
                  directory: "/tmp/one", closed: true),
            .init(id: "Flock/two", name: "Two", sessions: [session("Flock/b", "Review", "claude", archived: false),
                                                          session("Flock/c", "Plan", "claude", archived: true, at: now)]),
            .init(id: "Herdr/x", name: "Herdr", sessions: [session("Herdr/d", "Other", "claude", archived: false)]),
        ]
        return catalog
    }

    private var sessions: [RecentSession] {
        RecentBrowser.sessions(in: catalog, facts: [
            "Flock/a": SessionFacts(lastActive: now.addingTimeInterval(-3 * 86_400), messages: 5, model: "Model A", contextTokens: 20, contextWindow: 80),
            "Flock/b": SessionFacts(lastActive: now.addingTimeInterval(-3600), messages: 9),
        ])
    }

    private func ids(_ browser: RecentBrowser, matches: Set<String> = [], order: RecentOrder = RecentOrder(.lastActive)) -> [String] {
        browser.results(sessions, messageMatches: matches, order: [order], now: now).map(\.id)
    }

    @Test func listsNativeOpenAndArchivedSessions() {
        #expect(ids(RecentBrowser()) == ["Flock/b", "Flock/a", "Flock/c"])
        #expect(sessions.first { $0.id == "Flock/a" }?.contextPercentage == 25)
        #expect(sessions.first { $0.id == "Flock/b" }?.contextPercentage == nil)
    }

    @Test func groupsOpenBeforeArchivedInOrder() {
        func rows(_ browser: RecentBrowser) -> [String?] {
            let results = browser.results(sessions, messageMatches: [], order: [RecentOrder(.name, order: .forward)], now: now)
            return RecentGroup.rows(RecentGroup.groups(results)).map { $0?.id }
        }
        var browser = RecentBrowser()
        #expect(rows(browser) == [nil, "Flock/b", nil, "Flock/a", "Flock/c"])
        browser.isOpen = false
        #expect(rows(browser) == [nil, "Flock/a", "Flock/c"])
        browser.search = "nothing"
        #expect(rows(browser).isEmpty)
    }

    @Test func onlyOpenSessionsHaveAnActivity() {
        func activity(_ status: String, provider: String? = "claude", archived: Bool = false, handoff: String? = nil) -> PaneActivity? {
            var catalog = catalog
            catalog.workspaces[1].sessions = [.init(id: "Flock/b", name: "Review", directory: "/tmp", provider: provider, terminalID: "",
                                                    status: status, archived: archived)]
            catalog.workspaces[1].sessions[0].handoffTerminalID = handoff
            return RecentBrowser.sessions(in: catalog, facts: [:]).first { $0.id == "Flock/b" }!.activity
        }
        #expect(activity("blocked") == .waitingOnUser)
        #expect(activity("connecting") == .working)
        #expect(activity("done") == .done)
        #expect(activity("idle", provider: nil) == .shell)
        #expect(activity("live", handoff: "flock-cli") == .shell)
        #expect(activity("done", archived: true) == nil)
    }

    @Test func combinesFilters() {
        var browser = RecentBrowser()
        browser.provider = .claude
        #expect(ids(browser) == ["Flock/b", "Flock/c"])
        browser.isOpen = false
        #expect(ids(browser) == ["Flock/c"])
        browser.model = .unknown
        #expect(ids(browser) == ["Flock/c"])
        browser.period = .month
        #expect(ids(browser).isEmpty)
        browser = RecentBrowser()
        browser.model = .named("Model A")
        #expect(ids(browser) == ["Flock/a"])
        browser = RecentBrowser()
        browser.period = .day
        #expect(ids(browser) == ["Flock/b"])
        browser.period = .week
        browser.workspace = "Flock/one"
        #expect(ids(browser) == ["Flock/a"])
    }

    @Test func searchesFieldsAndMessages() {
        var browser = RecentBrowser()
        for query in [" regression ", "MODEL A", "/tmp/Fix", "codex"] {
            browser.search = query
            #expect(ids(browser) == ["Flock/a"])
        }
        #expect(ids(browser, matches: ["Flock/c"]) == ["Flock/a", "Flock/c"])
        browser.isOpen = true
        #expect(ids(browser, matches: ["Flock/c"]).isEmpty)
        browser.search = "one"
        #expect(browser.closedWorkspaces(in: catalog).map(\.id) == ["Flock/one"])
        browser.search = "two"
        #expect(browser.closedWorkspaces(in: catalog).isEmpty)
    }

    @Test func tellsActiveFilters() {
        var browser = RecentBrowser()
        browser.search = "  "
        #expect(!browser.isFiltered)
        browser.search = "a"
        #expect(browser.isFiltered)
        for change in [{ $0.provider = .codex }, { $0.model = .unknown }, { $0.workspace = "a" }, { $0.period = .day }, { $0.isOpen = false }]
            as [(inout RecentBrowser) -> Void] {
            var browser = RecentBrowser()
            change(&browser)
            #expect(browser.isFiltered)
        }
    }

    @Test func revisionChangesWithATurnButNotWithinIt() {
        func revision(_ status: String, archived: Bool = false) -> RecentSession.Revision {
            var catalog = catalog
            catalog.workspaces[1].sessions[0].status = status
            catalog.workspaces[1].sessions[0].archived = archived
            return RecentBrowser.sessions(in: catalog, facts: [:]).first { $0.id == "Flock/b" }!.revision
        }
        #expect(revision("working") == revision("blocked"))
        #expect(revision("working") != revision("done"))
        #expect(revision("idle") != revision("done"))
        #expect(revision("done") != revision("done", archived: true))
    }

    @Test func unknownValuesComeLastInBothDirections() {
        #expect(ids(RecentBrowser(), order: RecentOrder(.messages)) == ["Flock/b", "Flock/a", "Flock/c"])
        #expect(ids(RecentBrowser(), order: RecentOrder(.messages, order: .forward)) == ["Flock/a", "Flock/b", "Flock/c"])
        #expect(ids(RecentBrowser(), order: RecentOrder(.archived)) == ["Flock/c", "Flock/a", "Flock/b"])
        #expect(ids(RecentBrowser(), order: RecentOrder(.name, order: .forward)) == ["Flock/a", "Flock/c", "Flock/b"])
    }
}
