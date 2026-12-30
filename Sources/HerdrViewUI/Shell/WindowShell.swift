import AppKit
import HerdrKit
import PerfKit
import ShellKit
import SwiftUI

/// Window content: the shell host with the sidebar and the splits of `model`, and the window toolbar. SwiftUI hosts
/// the shell; AppKit lays out sidebar, splits and toolbar (docs/design-rationale.md#mail-style-shell).
struct WindowShell: View {
    let model: WindowModel

    var body: some View {
        let _ = Perf.event("WindowShell.body", .views)
        // Only the split items take the toolbar inset from AppKit. Keep the overlay below the toolbar.
        WindowShellRepresentable(model: model)
            .ignoresSafeArea(.container, edges: .top)
            .frame(minWidth: Self.minimumWidth(of: model))
            .overlay(alignment: .top) { ErrorBanner(model: model) }
    }

    /// Narrowest window content width: the expanded sidebar at its width, so a window resize never squeezes it, and
    /// every split at its minimum as far as the screen allows.
    static func minimumWidth(of model: WindowModel) -> CGFloat {
        model.room(for: model.sidebar).chrome + model.detailFloor(of: model.arrangement)
    }
}

private struct WindowShellRepresentable: NSViewControllerRepresentable {
    let model: WindowModel
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @Environment(\.transcriptScrollObserver) private var scrollObserver

    func makeCoordinator() -> WindowShellCoordinator {
        WindowShellCoordinator(
            model: model, services: services, prefixEnabled: prefixEnabled,
            scrollObserver: scrollObserver
        )
    }

    func makeNSViewController(context: Context) -> NSViewController { context.coordinator.host.viewController }

    func updateNSViewController(_ controller: NSViewController, context: Context) {
        context.coordinator.prefixEnabled = prefixEnabled
    }

    /// The shell fills the proposed size. The default, the Auto Layout fitting size of the shell, follows the column
    /// constraints: during a divider drag the shell came out narrower than the window, and SwiftUI centered it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NSViewController, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Connects `WindowModel` to the shell host and the window toolbar: model changes become host layouts and toolbar
/// states, user actions in either become model changes. Sidebar and split contents are SwiftUI views in hosting
/// controllers, with the environment of the window passed on explicitly (nested hosting controllers inherit none).
@MainActor
final class WindowShellCoordinator: ShellHostDelegate, WindowToolbarActions {
    let model: WindowModel
    private let services: AppServices
    private let scrollObserver: TranscriptScrollObserver?
    private(set) var host: ShellHost!
    private var toolbar: WindowToolbar!
    var prefixEnabled: Bool {
        didSet {
            if prefixEnabled != oldValue { toolbar.apply(toolbarState) }
        }
    }

    init(
        model: WindowModel, services: AppServices, prefixEnabled: Bool,
        scrollObserver: TranscriptScrollObserver?
    ) {
        self.model = model
        self.services = services
        self.prefixEnabled = prefixEnabled
        self.scrollObserver = scrollObserver
        let shell = SplitShellController(
            sidebar: hosting(Sidebar(model: model), name: "sidebar"),
            makeColumn: { [unowned self] id in
                let column = hosting(SplitPane(model: model, split: id), name: "split \(id)")
                model.registerColumn(column.view, for: id)
                return column
            }
        )
        host = shell
        host.delegate = self
        host.onWindow = { [weak self] window in self?.toolbar.install(in: window) }
        toolbar = SplitToolbar(splitView: host.columnSplitView, sidebarTarget: host.sidebarToggleTarget, actions: self)
        model.renameSession = { [weak self] in self?.renameSession($0) ?? false }
        track()
    }

    /// `name` becomes the accessibility and debugging identifier of the hosting view.
    private func hosting<V: View>(_ view: V, name: String) -> NSViewController {
        let controller = NSHostingController(rootView: view
            .environment(services)
            .environment(\.transcriptScrollObserver, scrollObserver)
            .focusedSceneValue(\.windowModel, model))
        // The split view sizes the columns; the window toolbar and title belong to the shell.
        controller.sizingOptions = []
        controller.sceneBridgingOptions = []
        controller.view.identifier = NSUserInterfaceItemIdentifier(name)
        return controller
    }

    /// Applies the model to host and toolbar, then again on the next change of anything read here.
    private func track() {
        let (layout, state, title) = withObservationTracking {
            (shellLayout, toolbarState, windowTitle)
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        let window = host.viewController.view.window
        host.apply(layout, animated: model.sidebarAnimates && window?.isVisible == true)
        toolbar.apply(state)
        // Hidden in the title bar; the Window menu and Mission Control still name the window.
        if let window, window.title != title { window.title = title }
    }

    private var shellLayout: ShellLayout {
        let divider = Double(SplitShellController.columnDivider) * Double(model.layout.visibleSplits.count - 1)
        let scale = WindowRoom.columnScale(
            minimum: model.minimumDetailWidth(of: model.layout),
            floor: model.detailFloor(of: model.layout),
            dividers: divider
        )
        return ShellLayout(
            sidebarCollapsed: model.sidebar.isCollapsed,
            sidebarWidth: model.sidebarWidth,
            columns: model.layout.visibleSplits.map {
                ShellLayout.Column(id: $0.id, weight: $0.weight, minimum: model.minimumWidth(of: $0) * scale)
            }
        )
    }

    private var toolbarState: WindowToolbarState {
        let snapshot = services.session.snapshot
        let navigator = SessionNavigator(snapshot, agents: services.agentSupport)
        var state = WindowToolbarState()
        var sections: [WindowToolbarLayout.Section] = []
        let arrangement = model.arrangement
        for split in arrangement.visibleSplits {
            let pane = split.pane.flatMap(snapshot.pane)
            state.titles[split.id] = title(of: pane, snapshot: snapshot, focused: arrangement.splits.count == 1 || arrangement.focused == split.id)
            let hasModes = model.sessions == nil && pane.map { navigator.hasChat($0.id) } == true
            sections.append(.init(split: split.id, hasModes: hasModes))
            if hasModes { state.modes[split.id] = split.mode }
            if pane != nil { state.terminalEnabled.insert(split.id) }
        }
        state.slots = WindowToolbarLayout.slots(for: sections)
        if model.sessions != nil {
            let key = services.shellBindings(prefixEnabled: prefixEnabled).menuKeyEquivalent(for: .openInTerminal)
            state.sessionTerminalHelp = "Open in Terminal" + (key.map { " (\($0))" } ?? "")
        }
        return state
    }

    private func title(of pane: Pane?, snapshot: SessionSnapshot, focused: Bool) -> SplitTitleContent {
        guard let pane else { return SplitTitleContent(focused: focused) }
        let subtitle = model.sessions == nil ? snapshot.tab(pane.tabID)?.label : pane.displayAgent
        let folder = model.sessionFolder(of: pane)
        let workspace = snapshot.workspace(pane.workspaceID)?.label
        let location = [folder == nil ? workspace : nil, subtitle]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")
        return SplitTitleContent(
            activity: model.activity(of: pane), title: PaneRow.title(of: pane, agent: snapshot.agent(in: pane.id), agents: services.agentSupport),
            location: location, folder: folder, focused: focused
        )
    }

    private var windowTitle: String {
        let snapshot = services.session.snapshot
        guard let pane = model.focusedPane.flatMap(snapshot.pane) else { return "Flock" }
        return PaneRow.title(of: pane, agent: snapshot.agent(in: pane.id), agents: services.agentSupport)
    }

    // MARK: ShellHostDelegate

    func shellHostToggledSidebar() { model.perform(.toggleSidebar) }

    func shellHostSidebarChanged(collapsed: Bool) {
        model.sidebar = model.sidebar.columnRequested(hidesColumn: collapsed, preference: .current)
    }

    func shellHostResizedSidebar(width: Double) { model.sidebarWidth = width }

    func shellHostDraggedDivider(_ index: Int, leftWidth: Double, rightWidth: Double) {
        model.layout.dragDivider(index, leftWidth: leftWidth, rightWidth: rightWidth)
    }

    func shellHostLaidOutColumns(width: Double) { model.detailLaidOut(width: width) }

    func shellHostPlacedColumns(_ frames: [UUID: CGRect]) {
        if model.splitFrames != frames { model.splitFrames = frames }
    }

    // MARK: WindowToolbarActions

    func focus(_ split: UUID) { model.layout.focus(split) }

    func setMode(_ mode: SplitMode, of split: UUID) { model.layout.setMode(mode, of: split) }

    func openInTerminal(_ split: UUID) {
        guard let pane = model.layout.splits.first(where: { $0.id == split })?.pane else { return }
        model.openInTerminal(.pane(pane))
    }

    func closeSplit(_ split: UUID) {
        model.layout.focus(split)
        model.perform(.closeSplit)
    }

    func quickSwitch(_ split: UUID) { model.toggleCommandBar(on: split) }

    func editTitle(_ split: UUID, from anchor: SessionTitleAnchor) {
        showTitle(split, from: anchor, rename: false)
    }

    private func showTitle(_ split: UUID, from anchor: SessionTitleAnchor, rename: Bool) {
        guard let pane = model.layout.splits.first(where: { $0.id == split })?.pane else { return }
        model.sessions?.edit(pane, from: anchor, rename: rename) { [weak model] in
            guard let model, model.layout.splits.first(where: { $0.id == split })?.pane == pane,
                  let current = model.services.session.snapshot.pane(pane) else { return nil }
            return model.sessionFolder(of: current)
        }
    }

    func newSplit() { model.perform(.newSplit) }

    private func renameSession(_ pane: PaneID) -> Bool {
        guard services.session.snapshot.pane(pane) != nil else { return false }
        if model.focusedPane != pane {
            model.show(pane, target: .splitShowingPane)
            // Context menus can target a hidden session before the toolbar observes the layout change.
            toolbar.apply(toolbarState)
        }
        let split = model.layout.focusedSplit.id
        guard model.focusedPane == pane, let anchor = toolbar.titleAnchor(of: split) else { return false }
        showTitle(split, from: anchor, rename: true)
        return true
    }
}
