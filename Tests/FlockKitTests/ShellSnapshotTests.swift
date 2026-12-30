@testable import FlockKit
import Testing

@Suite struct ShellSnapshotTests {
    @Test func startupDistinguishesNewSessionsFromRestoringHistory() {
        var catalog = Catalog()
        let session = Catalog.Session(
            id: "Flock/chat", name: "Chat", directory: "/work", provider: "codex",
            sessionID: nil, terminalID: "", status: "connecting", hasSent: false
        )
        catalog.workspaces = [.init(id: "Flock/a", name: "A", sessions: [session])]
        #expect(catalog.shellSnapshot.agents.first?.status == .connecting)
        #expect(catalog.shellSnapshot.agents.first?.hasSent == false)
        catalog.workspaces[0].sessions[0].hasSent = true
        #expect(catalog.shellSnapshot.agents.first?.status == .connecting)
        #expect(catalog.shellSnapshot.agents.first?.hasSent == true)
        catalog.workspaces[0].sessions[0].status = "working"
        #expect(catalog.shellSnapshot.agents.first?.status == .working)
    }

    @Test func cliHandoffSwitchesContentWithoutReplacingThePane() throws {
        var catalog = Catalog()
        let agent = Catalog.Session(
            id: "Flock/chat", name: "Original", directory: "/work", provider: "codex",
            sessionID: "thread-1", terminalID: "", status: "idle"
        )
        catalog.workspaces = [.init(id: "Flock/a", name: "A", sessions: [agent])]
        let before = catalog.shellSnapshot
        catalog.workspaces[0].sessions[0].handoffTerminalID = "flocktest"
        let during = catalog.shellSnapshot
        let pane = try #require(during.panes.first)
        #expect(pane.id == before.panes.first?.id)
        #expect(pane.tabID == before.tabs.first?.id)
        #expect(pane.terminalID.rawValue == "flocktest")
        #expect(pane.agentSession == nil)
        #expect(during.agents.isEmpty)
        catalog.workspaces[0].sessions[0].handoffTerminalID = nil
        #expect(catalog.shellSnapshot == before)
    }

    @Test func movingAndReconnectingKeepsShellIdentity() throws {
        var catalog = Catalog()
        var agent = Catalog.Session(
            id: "Flock/chat", name: "Original", directory: "/work", provider: "codex",
            sessionID: "thread-1", terminalID: "", status: "working"
        )
        catalog.workspaces = [
            .init(id: "Flock/a", name: "A", sessions: [agent]),
            .init(id: "Flock/b", name: "B", sessions: []),
        ]
        let before = catalog.shellSnapshot
        let original = try #require(before.panes.first)
        #expect(original.id.rawValue == agent.id)
        #expect(original.tabID.rawValue == agent.id)
        #expect(original.terminalID.rawValue == agent.id)
        #expect(original.agentSession?.sessionID == agent.id)

        agent.name = "Renamed"
        agent.sessionID = "thread-2"
        catalog.workspaces[0].sessions = []
        catalog.workspaces[1].sessions = [agent]
        let after = catalog.shellSnapshot
        let moved = try #require(after.panes.first)
        #expect(moved.workspaceID.rawValue == "Flock/b")
        #expect(moved.id == original.id)
        #expect(moved.tabID == original.tabID)
        #expect(moved.terminalID == original.terminalID)
        #expect(moved.agentSession == original.agentSession)
        #expect(after.agents.first?.session == original.agentSession)
        #expect(after.tabs.first?.workspaceID == moved.workspaceID)
    }

    @Test func onlyOpenNativeSessionsReachShellAndTerminalKeepsBackendID() {
        var catalog = Catalog()
        let terminal = Catalog.Session(
            id: "Flock/terminal", name: "Terminal", directory: "/", provider: nil, terminalID: "core", status: "live"
        )
        let archived = Catalog.Session(
            id: "Flock/old", name: "Old", directory: nil, provider: "claude", terminalID: "", status: "done", archived: true
        )
        let legacy = Catalog.Session(
            id: "Herdr/legacy", name: "Legacy", directory: nil, provider: nil, terminalID: "other", status: "live"
        )
        catalog.workspaces = [
            .init(id: "Flock/closed", name: "Closed", sessions: [], closed: true),
            .init(id: "Flock/open", name: "Open", sessions: [archived, legacy, terminal]),
        ]
        let snapshot = catalog.shellSnapshot
        #expect(snapshot.workspaces.map { $0.id.rawValue } == ["Flock/open"])
        #expect(snapshot.tabs.map { $0.id.rawValue } == [terminal.id])
        #expect(snapshot.panes.map { $0.terminalID.rawValue } == ["core"])
        #expect(snapshot.agents.isEmpty)
    }
}
