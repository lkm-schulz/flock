@testable import FlockKit
import Foundation
import Testing

@Suite struct CatalogTests {
    @Test func archivedSessionsFollowResumeOrderAcrossWorkspaces() {
        func archived(_ id: String, _ time: Double) -> Catalog.Session {
            var session = Catalog.Session(id: id, name: id, directory: nil, provider: nil, terminalID: "", status: "done")
            session.archived = true
            session.archivedAt = Date(timeIntervalSince1970: time)
            return session
        }
        var catalog = Catalog()
        catalog.workspaces = [
            .init(id: "Flock/a", name: "A", sessions: [archived("Flock/old", 1), archived("other", 4)]),
            .init(id: "Flock/b", name: "B", sessions: [archived("Flock/new", 2)], closed: true),
        ]
        #expect(catalog.archivedSessions.map { $0.session.id } == ["Flock/new", "Flock/old"])
        catalog.workspaces[1].sessions[0].archived = false
        #expect(catalog.archivedSessions.first?.session.id == "Flock/old")
        catalog.workspaces[0].sessions[0].archived = false
        #expect(catalog.archivedSessions.isEmpty)
    }

    @Test func menuPrioritizesInputThenUnseenResults() {
        var catalog = Catalog()
        let sessions = ["working", "done", "blocked"].map {
            Catalog.Session(id: "Flock/" + $0, name: $0, directory: "/work", provider: "codex", terminalID: "", status: $0)
        }
        catalog.workspaces = [.init(id: "Flock/project", name: "Project", sessions: sessions)]
        #expect(MenuActivity(catalog).indicator == .waiting)
        catalog.workspaces[0].sessions[2].status = "idle"
        #expect(MenuActivity(catalog).indicator == .done)
        catalog.workspaces[0].sessions[1].archived = true
        #expect(MenuActivity(catalog).indicator == .working)
        #expect(MenuActivity(catalog, error: "Unavailable").indicator == .waiting)
    }

    @Test func menuFollowsSidebarOrderAndKeepsActivityGroupsSeparate() {
        func session(_ id: String, _ status: String, provider: String? = "codex") -> Catalog.Session {
            .init(id: id, name: id, directory: nil, provider: provider, terminalID: "", status: status)
        }
        var archived = session("Flock/old", "done")
        archived.archived = true
        var catalog = Catalog()
        catalog.workspaces = [
            .init(id: "Flock/a", name: "Project", sessions: [
                session("Flock/chat", "idle"), session("Flock/run", "connecting"), archived,
                session("Flock/terminal", "working", provider: nil), session("Herdr/legacy", "blocked")
            ]),
            .init(id: "Flock/b", name: "Empty", sessions: []),
            .init(id: "Flock/c", name: "Project", sessions: [session("Flock/result", "done"), session("Flock/input", "blocked")]),
            .init(id: "Flock/d", name: "Closed", sessions: [session("Flock/closed", "working")], closed: true),
            .init(id: "Herdr/e", name: "Legacy", sessions: [])
        ]

        let menu = MenuActivity(catalog)
        let groups = menu.groups(for: .byWorkspace)
        #expect(groups.map(\.heading) == ["Project", "Empty", "Project"])
        #expect(groups.map { $0.entries.map(\.id) } == [
            ["Flock/chat", "Flock/run", "Flock/terminal"], [], ["Flock/result", "Flock/input"]
        ])
        #expect(groups.flatMap(\.entries).map(\.activity) == [.idle, .working, .shell, .done, .waitingOnUser])
        let activity = menu.groups(for: .activityOnly)
        #expect(activity.allSatisfy { $0.heading == nil })
        #expect(activity.map { $0.entries.map(\.id) } == [["Flock/input"], ["Flock/run"], ["Flock/result"]])
        #expect(menu.activeCount == 2)
        #expect(menu.indicator == .waiting)
    }

    @Test func resumeCommand() {
        var session = Catalog.Session(id: "Flock/1", name: "Chat", directory: "/Sam's project", provider: "claude",
                                      sessionID: "abc", terminalID: "", status: "live", hasSent: false)
        #expect(session.resumeCommand == nil)
        session.hasSent = true
        #expect(session.resumeCommand == #"cd '/Sam'\''s project' && claude --resume 'abc'"#)

        session.pendingFork = ForkSettings([])
        #expect(session.resumeCommand == nil)

        var codex = Catalog.Session(id: "Flock/2", name: "Chat", directory: "/work", provider: "codex",
                                    terminalID: "", status: "disconnected")
        #expect(codex.resumeCommand == nil)
        codex.sessionID = "thread"
        #expect(codex.resumeCommand == "cd '/work' && codex resume 'thread'")

        let other = Catalog.Session(id: "Flock/3", name: "Chat", directory: "/work", provider: "antigravity",
                                    sessionID: "abc", terminalID: "", status: "live")
        #expect(other.resumeCommand == nil)
    }

    @Test func sessionDirectory() throws {
        var shell = Catalog.Session(id: "Flock/1", name: "Shell", directory: "/start", provider: nil,
                                    terminalID: "t1", status: "live")
        #expect(try shell.currentDirectory { "/live/" + $0 } == "/live/t1")
        shell.status = "disconnected"
        #expect(try shell.currentDirectory() == "/start")
        let agent = Catalog.Session(id: "Flock/2", name: "Chat", directory: "/worktree", provider: "codex",
                                    terminalID: "", status: "live")
        #expect(try agent.currentDirectory() == "/worktree")
    }

    @Test func preserveTerminalWhenCoreIsOffline() throws {
        let data = Data(#"{"terminals":[{"address":"t1","cwd":"/work","state":"live","agent":"zsh"}]}"#.utf8)
        let core = try JSONDecoder().decode(CoreTerminals.self, from: data)
        var catalog = Catalog()
        catalog.refresh("Core", with: core.workspaces)
        catalog.refresh("Core", with: nil)
        catalog.refresh("Herdr", with: [])
        #expect(catalog.unavailable == ["Core"])
        let shell = try #require(catalog.workspaces.first?.sessions.first)
        #expect(shell.id == "Core/t1")
        #expect(shell.terminalID == "t1")
        #expect(shell.provider == nil)
        #expect(shell.sessionID == nil)
        catalog.refresh("Core", with: [])
        #expect(catalog.workspaces.isEmpty)
        #expect(catalog.unavailable.isEmpty)
    }
}
