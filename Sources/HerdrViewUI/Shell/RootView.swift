import AppKit
import HerdrKit
import KeymapKit
import PerfKit
import ShellKit
import SwiftUI
import ThemeKit

/// One window: sidebar of Herdr workspaces, tabs and panes; detail of side-by-side splits.
/// Restores its splits and sidebar visibility per window through scene storage.
public struct RootView: View {
    /// Token a link opened this window with, to claim the link layout; nil for windows opened otherwise.
    let token: UUID?
    @Environment(AppServices.self) private var services
    @State private var model: WindowModel?
    @State private var pendingURL: URL?

    public init(token: UUID? = nil) {
        self.token = token
    }

    public var body: some View {
        Group {
            if let model {
                WindowContent(model: model, token: token)
            } else {
                Color.clear.onAppear {
                    services.start()
                    model = WindowModel(services: services)
                }
            }
        }
        .modifier(MessageTimeDay())
        // Any existing window takes a link, so links reuse windows; SwiftUI opens a new one only when none exists.
        // Links queue in the directory until a window restored its layout, so an early link is never dropped.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL { url in
            if let model, model.sessions != nil { receive(url, in: model) }
            else if services.makeSessionWindow == nil { services.windows.receive(url, from: model?.id) }
            else { pendingURL = url }
        }
        .onChange(of: model?.id) { _, _ in
            if let pendingURL, let model {
                receive(pendingURL, in: model)
                self.pendingURL = nil
            }
        }
    }
    private func receive(_ url: URL, in model: WindowModel) {
        Task {
            do {
                if url.host != "settings" { try await model.sessions?.refreshSessions() }
                services.windows.receive(url, from: model.id)
            } catch { model.commandError = error.localizedDescription }
        }
    }
}

private struct WindowContent: View {
    @Bindable var model: WindowModel
    let token: UUID?
    @Environment(AppServices.self) private var services
    @Environment(\.openWindow) private var openWindow
    @SceneStorage("layout") private var storedLayout: Data?
    /// Sidebar collapsed to the dock or hidden, per `collapsedSidebar`; the key predates the dock.
    @SceneStorage("sidebarHidden") private var sidebarHidden = false
    @SceneStorage("sidebarWidth") private var sidebarWidth = Double(SplitShellController.sidebarIdeal)
    @AppStorage(PreferenceKey.readDelay) private var readDelay = Int(SeenDwell.defaultDwell)
    @AppStorage(PreferenceKey.collapsedSidebar) private var collapsedSidebar = CollapsedSidebar.dock
    @State private var restored = false

    var body: some View {
        let _ = Perf.event("WindowContent.body", .views)
        WindowShell(model: model)
        .overlay(alignment: .bottom) {
            if let prefix = model.pendingPrefix {
                Text(verbatim: "\(MacKeyEquivalent(prefix)) …")
                    .font(.callout.monospaced()).padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .overlay { CommandBarOverlay(model: model) }
        .overlay {
            if let switcher = model.sessionSwitcher {
                SessionSwitcherOverlay(model: model, switcher: switcher)
            }
        }
        .focusedSceneValue(\.windowModel, model)
        .modifier(DevCommandReceiver(model: model))
        .windowTranslucency(services.theme)
        .onWindow { model.attach(to: $0) }
        .onDisappear { model.detach() }
        .sheet(isPresented: isRenaming) {
            RenameSheet(model: model, title: renameTitle, action: "Rename") { model.commitRename() } cancel: {
                model.renaming = nil
            }
        }
        .sheet(isPresented: isNamingTab) {
            RenameSheet(model: model, title: newTabTitle, action: "Create") { model.commitNewTab() } cancel: {
                model.namingTab = nil
            }
        }
        .confirmationDialog(closeTitle, isPresented: isClosing, titleVisibility: .visible) {
            Button("Close", role: .destructive) { model.commitClose() }
                .keyboardShortcut(.defaultAction)
            // Without an explicit cancel button the alert ignores the default action shortcut (docs/decisions.md).
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.sessions != nil {
                Text("Resume archived sessions from Recent. Terminal processes keep running.")
            } else {
                Text(model.closing.count > 1 ? "Herdr ends every process running in them." : "Herdr ends every process running in it.")
            }
        }
        .onAppear(perform: restore)
        .background {
            if let sessions = model.sessions { sessions.controls(layout: $model.layout, collapsedWorkspaces: $model.collapsedWorkspaces, token: token) }
            else { LayoutPersistence(model: model, stored: $storedLayout) }
        }
        .background { SidebarWidthPersistence(model: model, stored: $sidebarWidth) }
        .onChange(of: model.sidebar) { _, sidebar in sidebarHidden = sidebar.isCollapsed }
        .onChange(of: sidebarWidth) { _, width in if width != model.sidebarWidth { model.sidebarWidth = width } }
        // The window AppKit creates at launch receives its restored scene storage after `onAppear`. The model writes
        // its own state back at once, so a stored value that differs from the model is that late restoration.
        .onChange(of: storedLayout) { _, data in
            guard model.sessions == nil, let data, let layout = try? JSONDecoder().decode(SplitLayout.self, from: data), layout != model.layout
            else { return }
            model.restoreLayout(layout)
        }
        .onChange(of: readDelay, initial: true) {
            if model.sessions != nil { model.setReadDelay(TimeInterval(readDelay)) }
        }
        .onChange(of: sidebarHidden) { _, hidden in
            guard hidden != model.sidebar.isCollapsed else { return }
            model.restoreSidebar(SidebarMode(collapsed: hidden, preference: collapsedSidebar))
        }
        .onChange(of: collapsedSidebar) { _, preference in model.sidebar = model.sidebar.adopting(preference) }
        .onAppear { model.openSettings = { openWindow(id: SettingsView.windowID) } }
        .onAppear { services.windows.openWindow = { openWindow(id: "main", value: $0) } }
        .onChange(of: services.session.snapshot.panes.isEmpty, initial: true) { model.fillEmptyWindow() }
        // An agent finishing in the shown pane is done again; the window dwells on it once more before marking it seen.
        .onChange(of: focusedPaneStatus) { previous, current in
            guard current.pane == previous.pane, let pane = current.pane, current.status == .done, previous.status != .done
            else { return }
            model.paneFinished(pane)
        }
        .onChange(of: sidebarOrder) { previous, order in
            if model.sessions != nil { model.updateOpenSessions(Set(order.panes.map(\.pane))) }
            model.layout.replaceClosedPanes(previousOrder: previous.panes, order: order.panes, openWorkspaces: order.workspaces,
                                            collapsedWorkspaces: model.collapsedWorkspaces)
        }
        // Herdr sends no event for layout resizes; geometry may have changed while another app was in front.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await services.session.refresh() }
        }
        .onChange(of: services.theme.appearance, initial: true) { _, appearance in
            NSApp.appearance = appearance.nsAppearance
        }
    }

    private struct SidebarOrder: Equatable {
        let panes: [PanePlace]
        let workspaces: Set<WorkspaceID>
    }

    private var sidebarOrder: SidebarOrder {
        let snapshot = services.session.snapshot
        let panes = SessionNavigator(snapshot, agents: services.agentSupport).orderedPanes
        return SidebarOrder(panes: panes.map { PanePlace(pane: $0.id, workspace: $0.workspaceID) },
                            workspaces: model.sessions == nil ? [] : Set(snapshot.workspaces.map(\.id)))
    }

    private func restore() {
        guard !restored else { return }
        restored = true
        let opened = token.flatMap(services.windows.takeNewWindow)
        if let saved = opened?.saved {
            // Relaunch reopens windows in saved order; none takes focus from the front window.
            model.adopt(saved)
        } else {
            if let opened {
                model.adopt(opened.layout)
                model.makeKey()
            } else if model.sessions == nil, let storedLayout, let layout = try? JSONDecoder().decode(SplitLayout.self, from: storedLayout) {
                model.layout = layout
            }
            model.restoreSidebar(SidebarMode(collapsed: sidebarHidden, preference: collapsedSidebar))
            model.sidebarWidth = sidebarWidth
        }
        model.isRestored = true
        services.windows.register(model)
        model.fillEmptyWindow()
    }

    private var focusedPane: Pane? { model.focusedPane.flatMap(services.session.snapshot.pane) }
    private var focusedPaneStatus: PaneStatus { PaneStatus(pane: model.focusedPane, status: focusedPane?.agentStatus) }

    private var isRenaming: Binding<Bool> {
        Binding { model.renaming != nil } set: { if !$0 { model.renaming = nil } }
    }

    private var isClosing: Binding<Bool> {
        Binding { !model.closing.isEmpty } set: { if !$0 { model.closing = [] } }
    }

    private var newTabTitle: String {
        guard let workspace = model.namingTab.flatMap(services.session.snapshot.workspace) else { return "New Tab" }
        return "New Tab in “\(workspace.label.isEmpty ? workspace.id.rawValue : workspace.label)”"
    }

    private var isNamingTab: Binding<Bool> {
        Binding { model.namingTab != nil } set: { if !$0 { model.namingTab = nil } }
    }

    private var renameTitle: String {
        model.renaming.map { "Rename “\(model.displayName(of: $0))”" } ?? ""
    }

    private var closeTitle: String {
        switch model.closing.count {
        case 0: ""
        case 1: "Close “\(model.displayName(of: model.closing[0]))”?"
        default: "Close \(model.closing.count) \(HerdrTarget.pluralNoun(of: model.closing))?"
        }
    }
}

extension View {
    package func onWindow(_ action: @escaping (NSWindow) -> Void) -> some View {
        background(WindowReader(onWindow: action))
    }
}

private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { WindowReaderView(onWindow: onWindow) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowReaderView: NSView {
        let onWindow: (NSWindow) -> Void

        init(onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from nibs") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow(window) }
        }
    }
}

extension ThemeKit.Theme.Appearance {
    /// App-wide appearance; nil follows the system setting.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension FocusedValues {
    @Entry var windowModel: WindowModel?
}

/// Name dialog for a rename or a new entity. A sheet, not an `.alert`: alert text fields cannot take SwiftUI focus.
struct RenameSheet: View {
    @Bindable var model: WindowModel
    let title: String
    /// Title of the confirming button.
    let action: String
    let commit: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool
    @State private var selection: TextSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("Name", text: $model.renameText, selection: $selection)
                .focused($focused)
                .onSubmit(commit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(action, action: commit).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
        .task {
            focused = true
            selection = TextSelection(range: model.renameText.startIndex ..< model.renameText.endIndex)
        }
    }
}

/// Writes the window layout to scene storage. A separate view, so only its body observes `model.layout`; writes wait
/// until the layout rests, so a divider drag writes once at the end instead of on every step.
private struct LayoutPersistence: View {
    let model: WindowModel
    @Binding var stored: Data?

    var body: some View {
        Color.clear.task(id: model.layout) {
            // The first write (nothing stored yet) is immediate.
            await RestingWrite.store(
                model.layout, after: stored == nil ? .zero : RestingWrite.delay, current: { model.layout },
                store: { stored = try? JSONEncoder().encode($0) }
            )
        }
    }
}

/// Writes the sidebar width to scene storage, as `LayoutPersistence` writes the layout: only its body observes
/// `model.sidebarWidth`, and the write waits until the width rests, so a sidebar drag writes once at the end instead of
/// invalidating the window content on every step.
private struct SidebarWidthPersistence: View {
    let model: WindowModel
    @Binding var stored: Double

    var body: some View {
        Color.clear.task(id: model.sidebarWidth) {
            guard model.sidebarWidth != stored else { return }
            await RestingWrite.store(model.sidebarWidth, current: { model.sidebarWidth }, store: { stored = $0 })
        }
    }
}

/// Agent status of the pane the focused split shows, for change detection.
private struct PaneStatus: Equatable {
    var pane: PaneID?
    var status: AgentStatus?
}
