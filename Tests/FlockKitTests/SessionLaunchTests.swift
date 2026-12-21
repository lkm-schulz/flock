import FlockKit
import Testing

@Test func resumeSkipsTerminalWithoutChangingShortcuts() {
    var launch = SessionLaunch(directory: "/tmp")
    launch.move(-1)
    #expect(launch.selected == .terminal)
    launch.resume = " 1234 "
    #expect(launch.resumeID == "1234")
    #expect(!launch.available(.terminal))
    #expect(launch.selected == .codex)
    launch.move(-1)
    #expect(launch.selected == .antigravity)
    launch.move(1)
    #expect(launch.selected == .codex)
    launch.resume = "  "
    #expect(launch.resumeID == nil)
    launch.move(-1)
    #expect(launch.selected == .terminal)
}

@Test func launchRequiresDirectoryAndCompatibleProvider() {
    var launch = SessionLaunch(directory: "  ")
    #expect(!launch.canStart(.codex))
    launch.directory = "~/My Projects"
    #expect(launch.canStart(.terminal))
    launch.resume = "1234"
    #expect(!launch.canStart(.terminal))
    #expect(launch.canStart(.claude))
}

@Test func onlyCustomizedDraftsStayInSidebarAfterSwitchingPanes() {
    var launch = SessionLaunch(directory: "~/Code")
    #expect(launch.sidebarDirectory(focused: true) == "~/Code")
    #expect(launch.sidebarDirectory(focused: false) == nil)
    launch.move(1)
    #expect(launch.sidebarDirectory(focused: false) == nil)
    launch.resume = "session"
    #expect(launch.sidebarDirectory(focused: false) == "~/Code")
    launch.resume = "  "
    #expect(launch.sidebarDirectory(focused: false) == nil)
    launch.directory = "~/Other"
    #expect(launch.sidebarDirectory(focused: false) == "~/Other")
    launch.directory = "~/Code"
    #expect(launch.sidebarDirectory(focused: false) == nil)
}

@MainActor @Test func switchingWorkspacesHidesOnlyTheInactiveDraftAndKeepsItsFields() {
    let source = SessionDraft(initialDirectory: "~/Code")
    source.launch.directory = "~/Code/app"
    source.launch.resume = "session"
    let destination = SessionDraft(initialDirectory: "~/Other")
    source.switchedAway = true
    #expect(source.sidebarDirectory(focused: false) == nil)
    #expect(destination.sidebarDirectory(focused: true) == "~/Other")
    #expect(source.sidebarDirectory(focused: true) == "~/Code/app")
    source.reopen()
    let request = source.focusRequest
    source.reopen()
    #expect(source.focusRequest != request)
    #expect(source.sidebarDirectory(focused: false) == "~/Code/app")
    #expect(source.launch.resumeID == "session")
}

@Test func workspaceLaunchArguments() {
    #expect(FlockLaunch(["."], cwd: "/repo") == .workspace("/repo"))
    #expect(FlockLaunch(["ws", "open", "a b"], cwd: "/repo") == .workspace("/repo/a b"))
    #expect(FlockLaunch(["workspace", "open", "/other"], cwd: "/repo") == .workspace("/other"))
    #expect(FlockLaunch(["codex"], cwd: "/repo") == .agent(.codex))
    #expect(FlockLaunch(["./codex"], cwd: "/repo") == .workspace("/repo/codex"))
    #expect(FlockLaunch(["ws", "open", "codex"], cwd: "/repo") == .workspace("/repo/codex"))
    #expect(FlockLaunch(["ws", "list"], cwd: "/repo") == nil)
    #expect(FlockLaunch(["ws", "open"], cwd: "/repo") == nil)
    #expect(FlockLaunch([""], cwd: "/repo") == nil)
}

@MainActor @Test func openingWorkspaceStartsAtRootWithoutResuming() {
    let draft = SessionDraft(initialDirectory: "~/Code")
    draft.launch.directory = "~/Code/app"
    draft.launch.resume = "previous"
    draft.launch.selection = .claude
    draft.reopen(useWorkspaceDirectory: true)
    #expect(draft.launch.directory == "~/Code")
    #expect(draft.launch.resumeID == nil)
    #expect(draft.launch.selection == .claude)
}
