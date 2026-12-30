import FlockKit
import HerdrKit
import HerdrViewUI
import ShellKit
import SwiftUI

@MainActor @Observable
final class FlockScene: SessionWindow {
    let sessionStore: SessionCatalogStore
    let signIn: SignInCenter
    let windows: WindowStore
    var window = FlockWindow()
    var editor: Edit?
    var drafts: [WorkspaceID: SessionDraft] = [:]
    var activityPage: ActivityPage?
    var recent = false
    var archivePreview: ArchivePreview.Request?

    func searchMessages(_ query: String, workspace: String?, limit: Int) async throws -> [MessageHit] {
        try await FlockClient().searchMessages(query, workspace: workspace, limit: limit)
    }

    func previewArchive(_ hit: MessageHit, restored: @escaping @MainActor () -> Void) {
        archivePreview = .init(hit: hit, restored: restored)
    }

    var discovery = false
    var naming = false
    var name = ""
    private var forking: Set<String> = []
    var pending: String?
    private var popover: NSPopover?
    private var popoverPane: PaneID?
    private var titleDraft: SessionTitleDraft?

    init(sessionStore: SessionCatalogStore, signIn: SignInCenter, windows: WindowStore) {
        self.sessionStore = sessionStore
        self.signIn = signIn
        self.windows = windows
    }

    func controls(layout: Binding<SplitLayout>, collapsedWorkspaces: Binding<Set<WorkspaceID>>, token: UUID?) -> AnyView {
        AnyView(WindowControls(scene: self, layout: layout, collapsedWorkspaces: collapsedWorkspaces, token: token))
    }

    func workspaceDirectory(_ workspace: WorkspaceID) -> String? {
        sessionStore.catalog.workspaces.first { $0.id == workspace.rawValue }?.directory
    }

    func landing(_ workspace: WorkspaceID, shortcuts: Bool,
                 selectWorkspace: @escaping @MainActor (WorkspaceID) -> Void,
                 finish: (@MainActor (PaneID?) -> Void)?) -> AnyView {
        AnyView(WorkspaceLanding(scene: self, workspace: workspace, shortcuts: shortcuts,
                                 selectWorkspace: selectWorkspace, finish: finish))
    }

    func sessionPreview(_ pane: PaneID) -> AnyView {
        AnyView(SessionPreviewView(id: pane.rawValue, sessionStore: sessionStore))
    }

    func sidebarFooter() -> AnyView {
        AnyView(footer)
    }

    private var footer: some View {
        VStack(alignment: .leading) {
            if let error = sessionStore.connectionError ?? windows.recoveryError {
                Text(error).foregroundStyle(.secondary)
                if sessionStore.needsApproval {
                    Button("Open System Settings") { BackgroundService.openSettings() }
                }
                Button("Retry") { Task { await self.sessionStore.refresh() } }
            }
            footerControls
                .labelStyle(.iconButton)
                .buttonStyle(.borderless)
                // The taller click areas reach into the footer margins instead of growing the footer.
                .padding(.vertical, IconButtonLabelStyle.inlinePadding)
        }
    }

    private var footerControls: some View {
        HStack {
            Button("New Workspace", systemImage: "folder.badge.plus") { self.createWorkspace(directory: nil) }
                .help("New workspace")
            Menu {
                ForEach(Array(window.views.enumerated()), id: \.element.id) { index, view in
                    Button(view.name ?? "Temporary View \(index + 1)") { self.window.selectView(view.id) }
                }
                Divider()
                Button("New View") { self.window.addView() }
                Button("Rename View…") {
                    self.name = self.window.selectedView.name ?? ""
                    self.naming = true
                }
                Button("Close View") { self.window.closeView(self.window.selectedViewID) }
                Divider()
                Button("Browse Herdr and Terminals…") { self.discovery = true }
            } label: {
                if let name = window.selectedView.name {
                    Text(verbatim: name).lineLimit(1)
                } else {
                    Image(systemName: "rectangle.stack").accessibilityLabel("Views")
                }
            }
            .help("Switch or manage views")
            .menuStyle(.borderlessButton)
            Spacer()
            ActivityButton(scene: self)
            Button("Library", systemImage: "archivebox") { self.recent = true }
                .help("Library")
        }
    }

    func beginDraft(_ workspace: WorkspaceID, useWorkspaceDirectory: Bool) {
        if let draft = drafts[workspace] {
            draft.reopen(useWorkspaceDirectory: useWorkspaceDirectory)
        } else {
            drafts[workspace] = SessionDraft(directory: workspaceDirectory(workspace))
        }
    }

    func draftDirectory(_ workspace: WorkspaceID, focused: Bool) -> String? {
        drafts[workspace]?.sidebarDirectory(focused: focused)
    }

    private var reopenTask: Task<Void, Never>?

    var canReopenSession: Bool {
        sessionStore.catalog.workspaces.contains { space in
            space.native && space.sessions.contains { $0.native && $0.archived == true }
        }
    }

    func reopenSession() {
        // Resolve the next session only after the previous resume updates the catalog.
        let previous = reopenTask
        reopenTask = Task {
            await previous?.value
            guard let id = sessionStore.catalog.archivedSessions.first?.session.id else { return }
            do {
                try await sessionStore.execute(.resume(id))
                pending = id
            } catch {
                sessionStore.actionError = error.localizedDescription
            }
        }
    }

    func createWorkspace(directory: String?) {
        editor = .workspace(directory: directory)
    }

    func archiveSessions(_ panes: [PaneID]) async throws {
        try await sessionStore.execute(.archiveSessions(panes.map(\.rawValue)))
    }

    func moveSession(_ pane: PaneID, to workspace: WorkspaceID, before next: PaneID?) {
        Task {
            guard let source = sessionStore.snapshot.pane(pane), source.workspaceID != workspace else { return }
            await sessionStore.apply(.move(session: pane.rawValue, workspace: workspace.rawValue))
            // The manager appends. Resolve the insertion point in the returned sidebar order, excluding archived sessions.
            guard let next, sessionStore.snapshot.pane(pane)?.workspaceID == workspace,
                  let anchor = sessionStore.snapshot.pane(next)?.tabID,
                  let index = sessionStore.snapshot.tabs(in: workspace).firstIndex(where: { $0.id == anchor })
            else { return }
            await sessionStore.apply(.reorder(id: pane.rawValue, index: index))
        }
    }

    func sessionDirectory(_ pane: PaneID) async throws -> String {
        guard let session = sessionStore.catalog.session(pane.rawValue) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try await Task.detached { try session.currentDirectory() }.value
    }

    private var generatingTitles: Set<PaneID> = []

    func canGenerateTitle(_ pane: PaneID) -> Bool {
        guard let session = sessionStore.catalog.session(pane.rawValue) else { return false }
        return session.native && session.handoffTerminalID == nil && session.provider != nil && session.hasSent != false
            && !["connecting", "disconnected", "saved"].contains(session.status) && !generatingTitles.contains(pane)
    }

    func generateTitle(_ pane: PaneID) {
        guard canGenerateTitle(pane) else { return }
        generatingTitles.insert(pane)
        Task {
            defer { generatingTitles.remove(pane) }
            await sessionStore.apply(.generateTitle(id: pane.rawValue))
        }
    }

    func sessionID(_ pane: PaneID) -> String? {
        sessionStore.catalog.session(pane.rawValue)?.sessionID
    }

    func copySessionID(_ pane: PaneID) {
        if let id = sessionID(pane) { Self.copy(id) }
    }

    func sessionMenu(_ pane: PaneID, bindings: ShellKeyBindings?) -> AnyView {
        AnyView(menu(pane, bindings: bindings))
    }

    @ViewBuilder private func menu(_ pane: PaneID, bindings: ShellKeyBindings?) -> some View {
        let id = pane.rawValue
        if let session = sessionStore.catalog.session(id) {
            if session.handoffTerminalID != nil {
                Label("Exit the CLI to return to chat", systemImage: "terminal")
                    .disabled(true)
            } else {
                agentActions(session, pane: pane, bindings: bindings)
            }
            Menu("Move to Workspace") {
                ForEach(sessionStore.catalog.openWorkspaces.filter { !$0.sessions.contains { $0.id == id } }) { space in
                    Button(space.name) {
                        self.moveSession(PaneID(rawValue: id), to: WorkspaceID(rawValue: space.id), before: nil)
                    }
                }
            }
            if session.native, session.provider != nil, session.handoffTerminalID == nil {
                Button(generatingTitles.contains(pane) ? "Generating Title…" : "Generate Session Title") {
                    self.generateTitle(pane)
                }
                .disabled(!canGenerateTitle(pane))
                .keyboardShortcut(bindings?.shortcut(for: .generateSessionTitle))
            }
            if session.sessionID != nil {
                Button("Copy Session ID") { self.copySessionID(pane) }
                    .keyboardShortcut(bindings?.shortcut(for: .copySessionID))
            }
            if session.handoffTerminalID == nil, let command = session.resumeCommand {
                Button("Copy Resume Command") { Self.copy(command) }
            }
        }
    }

    @ViewBuilder private func agentActions(_ session: Catalog.Session, pane: PaneID, bindings: ShellKeyBindings?) -> some View {
        let id = pane.rawValue
        if session.native, let provider = session.provider.flatMap(Provider.init), provider != .terminal {
            Button("Continue in \(provider.name)", systemImage: "terminal") {
                Task {
                    do {
                        try await self.sessionStore.execute(.handoff(id))
                        self.pending = id
                    } catch { self.sessionStore.actionError = error.localizedDescription }
                }
            }
            .disabled(!session.canHandoff)
        }
        if session.provider == nil {
            ForEach(Provider.agents, id: \.self) { provider in
                Button("Start \(provider.name) Here") {
                    Task { await self.start(provider, in: id) }
                }
            }
        } else if session.status == "disconnected" {
            Button("Reconnect") { Task { await self.sessionStore.apply(.resume(id)) } }
        }
        if session.provider != nil { CatchUpButton(scene: self, id: id) }
        if session.provider != nil, session.status == "done" {
            Button("Mark as Read", systemImage: "envelope.open") {
                Task { await self.sessionStore.apply(.seen(id)) }
            }
        } else if session.provider != nil, session.status == "idle", session.hasSent != false {
            Button("Mark as Unread", systemImage: "envelope.badge") {
                Task { await self.sessionStore.apply(.unseen(id)) }
            }
        }
        if session.native, session.provider != nil, session.hasSent != false, session.sessionID != nil {
            Button(forking.contains(id) ? "Forking…" : "Fork session", systemImage: "arrow.triangle.branch") {
                guard self.forking.insert(id).inserted else { return }
                Task {
                    defer { self.forking.remove(id) }
                    do { self.pending = try await self.sessionStore.execute(.fork(session: id, beforePrompt: nil)) }
                    catch { self.sessionStore.actionError = error.localizedDescription }
                }
            }
            .disabled(forking.contains(id) || !["idle", "done"].contains(session.status))
        }
        if session.native, session.provider.flatMap(Provider.init)?.canReload == true {
            if session.provider == Provider.codex.rawValue, session.status == "working" {
                Button("Refresh Session Status", systemImage: "arrow.clockwise") {
                    Task { await self.sessionStore.apply(.refreshStatus(id)) }
                }
                .help("Check whether Codex has finished without interrupting the session")
            }
            ReloadSessionButton(session: session, sessionStore: sessionStore)
                .help(session.provider == Provider.codex.rawValue
                    ? "Load the session again to apply a changed auto-compaction threshold"
                    : "Restart Claude Code to apply changed settings")
        }
    }

    private func start(_ provider: Provider, in terminal: String) async {
        await signIn.attempt {
            self.pending = try await self.sessionStore.execute(.launch(terminal: terminal, provider: provider, directory: nil))
        } failed: { self.sessionStore.actionError = $0.localizedDescription }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func launchBlocked(_ pane: PaneID, focused: Bool) -> AnyView? {
        guard let session = sessionStore.catalog.session(pane.rawValue), session.archived != true else { return nil }
        if let path = session.missingFolder, session.status == "disconnected" {
            return AnyView(ContentUnavailableView {
                Label("Additional Folder Unavailable", systemImage: "folder.badge.questionmark")
            } description: {
                Text(verbatim: path).textSelection(.enabled)
            } actions: {
                Button("Retry") { Task { await self.sessionStore.apply(.resume(session.id)) } }
                Button("Remove Folder and Reconnect") {
                    Task { await self.sessionStore.apply(.removeMissingFolder(session: session.id, path: path)) }
                }
            })
        }
        guard let folder = session.pendingClaudeTrust else { return nil }
        return AnyView(ClaudeFolderConsent(folder: folder, session: session.id, store: sessionStore, focused: focused))
    }

    func terminal(_ pane: PaneID, control: Bool, attended: Bool) -> AnyView {
        if let session = sessionStore.catalog.session(pane.rawValue), session.provider == nil || session.handoffTerminalID != nil {
            return AnyView(Terminal(session: session, control: control, attended: attended))
        }
        return AnyView(EmptyView())
    }

    func edit(_ pane: PaneID, from anchor: SessionTitleAnchor, rename: Bool, details: @escaping @MainActor () -> SessionFolderInfo?) {
        guard let session = sessionStore.catalog.session(pane.rawValue) else { return }
        // The shortcut also fires while the popover is open; reopening would discard unsaved edits.
        if popover?.isShown == true, popoverPane == pane {
            if rename { titleDraft?.renameRequest += 1 }
            return
        }
        if popover?.isShown == true, titleDraft?.canDismiss == false {
            popover?.contentViewController?.view.window?.makeKey()
            return
        }
        popover?.close()
        let panel = NSPopover()
        panel.behavior = .transient
        let draft = SessionTitleDraft(name: session.name, notes: session.notes ?? "", rename: rename || details() == nil)
        titleDraft = draft
        panel.delegate = draft
        let editor = SessionTitle(session: session, sessionStore: sessionStore, draft: draft, details: details) { [weak panel] in
            panel?.close()
        }
        panel.contentViewController = NSHostingController(rootView: editor)
        popover = panel
        popoverPane = pane
        anchor.show(panel)
    }

    func refreshSessions() async throws {
        try await sessionStore.execute(.catalog)
    }
}

private struct WindowControls: View {
    @Bindable var scene: FlockScene
    @Binding var layout: SplitLayout
    @Binding var collapsedWorkspaces: Set<WorkspaceID>
    let token: UUID?
    @Environment(\.openWindow) private var openWindow
    @SceneStorage("windowID") private var restoredID = ""
    @State private var loaded = false

    private var retired: Set<String> {
        Set(scene.sessionStore.catalog.workspaces.flatMap(\.sessions).filter { $0.archived == true }.map(\.id))
    }

    private var interrupted: [(workspace: Catalog.Workspace, session: Catalog.Session)] {
        scene.sessionStore.connection == .live ? scene.sessionStore.catalog.interruptedSessions : []
    }

    private var paused: [(workspace: Catalog.Workspace, session: Catalog.Session)] {
        scene.sessionStore.connection == .live ? scene.sessionStore.catalog.pausedSessions : []
    }

    private var hasCutOffSessions: Bool { loaded && !(interrupted.isEmpty && paused.isEmpty) }

    private var needsInterruptionWindow: Bool {
        hasCutOffSessions && scene.sessionStore.interruptionWindow == nil
    }

    var body: some View {
        Color.clear
            .background {
                if loaded {
                    Color.clear.onWindow { scene.windows.attach($0, to: scene.window.id) }
                }
            }
            .onAppear {
                guard !loaded else { return }
                scene.window = scene.windows.claim(restoredID, token: token)
                restoredID = scene.window.id.uuidString
                scene.window.removeSessions(retired)
                collapsedWorkspaces = Set(scene.window.collapsedWorkspaces.map(WorkspaceID.init(rawValue:)))
                restore()
                loaded = true
                reveal()
            }
            .task {
                // Let SwiftUI claim restored scenes before opening the windows missing after a crash.
                await Task.yield()
                guard loaded, !Task.isCancelled else { return }
                for id in scene.windows.unclaimedWindows() { openWindow(id: "main", value: id) }
            }
            .onDisappear {
                if loaded { scene.windows.release(scene.window.id) }
                if scene.sessionStore.interruptionWindow == scene.window.id { scene.sessionStore.interruptionWindow = nil }
                loaded = false
            }
            .onChange(of: scene.pending) { _, _ in reveal() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
                guard let host = note.object as? NSWindow,
                      let placement = scene.windows.placement(for: scene.window.id, enteringFullScreen: host) else { return }
                scene.window.placement = placement
            }
            .onChange(of: scene.window.selectedViewID) { _, _ in restore() }
            .onChange(of: collapsedWorkspaces) { _, ids in
                guard loaded else { return }
                scene.window.collapsedWorkspaces = Set(ids.map(\.rawValue))
            }
            .onChange(of: layout) { _, value in
                guard loaded else { return }
                scene.window.updateColumns(value.splits.map { split in
                    (split.id, split.savedPane?.rawValue, split.landingWorkspace?.rawValue, split.weight)
                }, focus: value.focused, zoomed: value.zoomed, recency: value.recency)
            }
            .onChange(of: scene.sessionStore.catalog.openWorkspaces.map(\.id)) { _, ids in
                scene.drafts = scene.drafts.filter { ids.contains($0.key.rawValue) }
            }
            .onChange(of: retired) { _, ids in scene.window.removeSessions(ids) }
            .onChange(of: scene.window) { previous, window in
                scene.windows.save(window)
                if previous.collapsedWorkspaces != window.collapsedWorkspaces,
                   let error = scene.windows.recoveryError, scene.sessionStore.actionError == nil {
                    scene.sessionStore.actionError = "Couldn’t save workspace visibility: \(error)"
                }
            }
            .sheet(item: $scene.editor) { action in
                Editor(edit: action, sessionStore: scene.sessionStore) { scene.pending = $0 }
            }
            .sheet(item: $scene.archivePreview) { request in
                ArchivePreview(request: request, sessionStore: scene.sessionStore)
            }
            .sheet(item: $scene.activityPage) { page in
                SessionActivityView(scene: scene, page: page)
            }
            .onChange(of: needsInterruptionWindow, initial: true) {
                // Every window observes the same catalog. Only the first one presents.
                if scene.sessionStore.interruptionWindow == nil, needsInterruptionWindow {
                    scene.sessionStore.interruptionWindow = scene.window.id
                }
            }
            .sheet(isPresented: Binding(get: {
                hasCutOffSessions && scene.sessionStore.interruptionWindow == scene.window.id
            }, set: { _ in })) {
                // A container keeps the host of the sign-in window when the dialogs swap.
                ZStack {
                    if !paused.isEmpty {
                        PausedSessions(sessionStore: scene.sessionStore)
                    } else {
                        InterruptedSessions(sessionStore: scene.sessionStore, signIn: scene.signIn)
                    }
                }
                // Continuing interrupted sessions can require a sign-in while the paused ones show.
                .signInHost()
            }
            .sheet(isPresented: $scene.recent) {
                Recent(sessionStore: scene.sessionStore) { scene.pending = $0 }
            }
            .sheet(isPresented: $scene.discovery) {
                Discovery(sessionStore: scene.sessionStore) { scene.pending = $0 }
            }
            .alert("View Name", isPresented: $scene.naming) {
                TextField("View name", text: $scene.name)
                Button("Save") { scene.window.renameView(scene.window.selectedViewID, name: scene.name) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Flock", isPresented: Binding(get: { scene.sessionStore.actionError != nil }, set: {
                if !$0 { scene.sessionStore.actionError = nil }
            })) { Button("OK") { scene.sessionStore.actionError = nil } }
                message: { Text(scene.sessionStore.actionError ?? "") }
    }

    private func restore() {
        let view = scene.window.selectedView
        layout = SplitLayout(restoring: view.splits.map {
            var split = Split(id: $0.id, pane: $0.sessionID.map(PaneID.init(rawValue:)), weight: $0.weight)
            if let workspace = $0.landingWorkspace.map(WorkspaceID.init(rawValue:)) {
                let snapshot = scene.sessionStore.snapshot
                if let first = snapshot.tabs(in: workspace).first {
                    split.pane = snapshot.panes(in: first.id).first?.id
                } else if snapshot.workspace(workspace) != nil || scene.sessionStore.connection != .live {
                    split.landingWorkspace = workspace
                }
            }
            return split
        }, focused: view.focusedSplitID, zoomed: view.zoomed ?? false, recency: view.recency ?? [])
    }

    private func reveal() {
        guard loaded, let id = scene.pending else { return }
        if scene.sessionStore.catalog.openWorkspaces.contains(where: { $0.id == id }) {
            let workspace = WorkspaceID(rawValue: id)
            let snapshot = scene.sessionStore.snapshot
            if let tab = snapshot.tabs(in: workspace).first, let pane = snapshot.panes(in: tab.id).first {
                layout.reveal(pane.id, target: .splitShowingPane)
            } else {
                layout.showLanding(workspace)
            }
        } else {
            layout.reveal(PaneID(rawValue: id), target: .splitShowingPane)
        }
        scene.pending = nil
    }
}
