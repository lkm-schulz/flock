import HerdrKit
import KeymapKit
import PerfKit
import ShellKit
import SwiftUI

/// Workspaces → tabs → panes. Selecting a pane shows it in the focused split; ⌘-click and ⇧-click select several panes
/// (`SidebarSelection`) for closing them together. In a workspace whose tabs all have one pane, each tab collapses into
/// a single pane row; otherwise every tab is a disclosure group, so a one-pane tab beside a group never reads as a pane
/// of that group.
///
/// Reordering goes to Herdr and the new order arrives with the session events, animated: workspace sections drag between
/// each other, tab rows within their workspace, pane rows within their tab (a swap in the split tree).
/// Flock sessions can also cross section boundaries, which `onMove` cannot express.
///
/// The list never takes keyboard focus (`ListFocusRefusal`): keys belong to the panes, so a click selects a row
/// and the keyboard stays where it was.
struct Sidebar: View {
    @Bindable var model: WindowModel
    @Environment(AppServices.self) private var services
    /// Workspace order as shown; follows the snapshot inside an animation, since the list animates a row move only
    /// within a transaction and the snapshot changes outside of one.
    @State private var shownOrder: [WorkspaceID] = []

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(PreferenceKey.playfulAnimations) private var playfulAnimations = true
    @State private var archiveMotion = ArchiveMotion()
    @State private var bounce = ArchiveBounce()
    @State private var pops: [PaneID: ArchivePop] = [:]
    @Namespace private var sidebarSpace
    @State private var workspaceDrag: WorkspaceID?
    @State private var list = SidebarList()
    @State private var hintModifiers: KeyChord.Modifiers = []
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    var body: some View {
        let _ = Perf.event("Sidebar.body", .views)
        let live = services.session.snapshot
        let removed = model.sessions == nil ? [] : archiveMotion.removals(in: live, reduceMotion: reduceMotion)
        let snapshot = removed.isEmpty ? live : archiveMotion.previous
        let occupancy = PaneOccupancy(layout: model.arrangement, others: services.windows.layouts(excluding: model))
        let hints = numberHints
        let workspaceOrder = snapshot.orderedWorkspaces.map(\.id)
        // A workspace added or removed shows at once; a new order catches up after this update.
        let workspaces = Set(shownOrder) == Set(workspaceOrder)
            ? shownOrder.compactMap { id in snapshot.orderedWorkspaces.first { $0.id == id } }
            : snapshot.orderedWorkspaces
        ScrollViewReader { proxy in
            List(selection: selection) {
                ForEach(workspaces) { workspace in
                    let tabs = snapshot.tabs(in: workspace.id).compactMap { tab -> (HerdrKit.Tab, [Pane])? in
                        let panes = snapshot.panes(in: tab.id)
                        return panes.isEmpty ? nil : (tab, panes)
                    }
                    if !tabs.isEmpty || model.sessions != nil {
                        let expanded = expansion(of: workspace.id)
                        let header = WorkspaceHeader(model: model, workspace: workspace, panes: tabs.flatMap(\.1), expanded: expanded, number: hints.workspaces[workspace.id])
                            .background(ListFocusRefusal(list: list))
                            .id(workspace.id)
                        if model.sessions != nil {
                            Section {
                                if expanded.wrappedValue {
                                    let sessions = tabs.flatMap(\.1)
                                    ForEach(sessions) { pane in
                                        let row = PaneRow(model: model, pane: pane, agent: snapshot.agent(in: pane.id), subtitle: nil,
                                                          presence: occupancy.presence(of: pane.id), slot: occupancy.slot(of: pane.id),
                                                          number: hints.panes[pane.id])
                                        if playfulAnimations && removed.contains(pane.id) {
                                            row.hidden()
                                                .selectionDisabled()
                                                .onGeometryChange(for: CGRect.self) { [sidebarSpace] in
                                                    $0.frame(in: .named(sidebarSpace))
                                                } action: { frame in
                                                    if pops[pane.id] == nil {
                                                        pops[pane.id] = ArchivePop(row: row, frame: frame, start: Date())
                                                    }
                                                }
                                        } else {
                                            row.tag(SidebarItem.pane(pane.id))
                                                .draggable(SessionDrag(pane: pane.id, workspace: workspace.id))
                                                .moveDisabled(true)
                                                .dragConfiguration(DragConfiguration(allowMove: true))
                                                .modifier(SessionPreviewMenu(model: model, pane: pane, tab: snapshot.tab(pane.tabID)))
                                        }
                                    }
                                    .dropDestination(for: SessionDrag.self) { items, index in
                                        guard items.count == 1, let drag = items.first, (0...sessions.count).contains(index),
                                              services.session.snapshot.pane(drag.pane)?.workspaceID == drag.workspace
                                        else { return }
                                        if drag.workspace == workspace.id {
                                            guard let source = sessions.firstIndex(where: { $0.id == drag.pane }) else { return }
                                            move(IndexSet(integer: source), to: index, in: sessions.map(\.tabID)) {
                                                .tab($0, insertIndex: $1)
                                            }
                                        } else {
                                            let next = index < sessions.count ? sessions[index].id : nil
                                            model.sessions?.moveSession(drag.pane, to: workspace.id, before: next)
                                        }
                                    }
                                    if let directory = model.draftDirectory(workspace.id) {
                                        SidebarRow {
                                            Image(systemName: "plus")
                                                .foregroundStyle(.secondary)
                                                .frame(width: ActivityIcon.width)
                                            SidebarRowText(title: Text("New Session").italic(), detail: Text(directory))
                                            Spacer(minLength: 0)
                                        }
                                        .tag(SidebarItem.draft(workspace.id))
                                        .moveDisabled(true)
                                        .id(workspace.id.rawValue)
                                    }
                                }
                            } header: {
                                header.draggable(DockDrag.workspace(workspace.id))
                                    .dragConfiguration(DragConfiguration(allowMove: true))
                                    .onDragSessionUpdated { session in
                                        switch session.phase {
                                        case .initial, .active: workspaceDrag = workspace.id
                                        default: workspaceDrag = nil
                                        }
                                    }
                            }
                        } else {
                            Section(isExpanded: expanded) {
                                let collapses = tabs.allSatisfy { $0.1.count == 1 }
                                ForEach(tabs, id: \.0.id) { tab, panes in
                                    TabRows(model: model, tab: tab, panes: panes, snapshot: snapshot,
                                         collapses: collapses, occupancy: occupancy)
                                }
                                .onMove { source, destination in
                                    move(source, to: destination, in: tabs.map(\.0.id)) { .tab($0, insertIndex: $1) }
                                }
                            } header: {
                                header
                            }
                        }
                    }
                }
                .onMove(perform: model.sessions == nil ? { source, destination in
                    move(source, to: destination, in: workspaceOrder) { .workspace($0, insertIndex: $1) }
                } : nil)
            }
            .modifier(SessionReorderMotion(snapshot: model.sessions == nil ? nil : snapshot))
            .coordinateSpace(name: sidebarSpace)
            .overlay {
                ZStack {
                    ForEach(Array(pops.values), id: \.id) { pop in
                        pop.task {
                            do { try await Task.sleep(for: ArchiveMotion.overlayLifetime) } catch { return }
                            pops[pop.id] = nil
                        }
                    }
                }
                // Match the list coordinate space, which includes the area behind the toolbar.
                .ignoresSafeArea(.container, edges: .top)
            }
            .onChange(of: live, initial: true) {
                guard model.sessions != nil else { return }
                if removed.isEmpty { archiveMotion.previous = live }
                if !pops.isEmpty { pops = pops.filter { live.pane($0.key) == nil } }
            }
            .onChange(of: reduceMotion) {
                archiveMotion.previous = live
                pops.removeAll()
            }
            .task(id: removed) {
                guard !removed.isEmpty else {
                    bounce.apply(to: list.outline, playful: playfulAnimations)
                    return
                }
                if playfulAnimations {
                    do { try await Task.sleep(for: ArchiveMotion.hold) } catch { return }
                }
                bounce.prepare(in: list.outline)
                withAnimation(.smooth) { archiveMotion.previous = services.session.snapshot }
            }
            .listStyle(.sidebar)
            .overlay {
                // Native section moves only accept drops over headers or below the list.
                if let workspaceDrag {
                    WorkspaceInsertion(list: list, source: workspaceDrag, order: workspaces.map(\.id)) { index in
                        model.apply(.workspace(workspaceDrag, insertIndex: index))
                    }
                }
            }
            .background {
                if model.sessions != nil {
                    SidebarModifierHold(model: model, visible: $hintModifiers)
                    SidebarPreviewEvents(previews: model.sidebarPreviews)
                }
            }
            .onChange(of: workspaceOrder, initial: true) { old, new in
                if Set(old) == Set(new) { withAnimation(.smooth) { shownOrder = new } } else { shownOrder = new }
            }
            .overlay {
                if snapshot.workspaces.isEmpty, case .live = services.session.connection {
                    ContentUnavailableView("No Workspaces", systemImage: "square.stack.3d.up.slash")
                }
            }
            .safeAreaBar(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let update = services.installedUpdate { UpdateNotice(build: update) }
                    if let sessions = model.sessions { sessions.sidebarFooter() }
                    else { ConnectionLabel(state: services.session.connection).lineLimit(2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            // A nil anchor scrolls the minimum distance, and not at all while the row is visible.
            .onChange(of: model.arrangement.focusedSplit.landingWorkspace) { _, workspace in
                if let workspace { proxy.scrollTo(workspace) }
            }
            .onChange(of: model.arrangement.focusedSplit.draftWorkspace) { _, workspace in
                guard let workspace else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(workspace.rawValue)
                }
            }
            .onChange(of: model.focusedPane) { _, pane in
                guard let pane else { return }
                if let workspace = snapshot.pane(pane)?.workspaceID { model.collapsedWorkspaces.remove(workspace) }
                // Rows of a group expanded by this change exist only after the next layout pass.
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(pane) }
                }
            }
        }
    }

    private var numberHints: (workspaces: [WorkspaceID: Int], panes: [PaneID: Int]) {
        guard !hintModifiers.isEmpty, model.sessionSwitcher == nil else { return ([:], [:]) }
        let navigator = model.visibleNavigator
        let focusedWorkspace = model.focusedWorkspace
        lazy var agents = navigator.orderedAgentPanes
        var numbered: [ShellCommand.SessionScope: [PaneID]] = [:]
        lazy var orderedWorkspaces = services.session.snapshot.orderedWorkspaces
        var workspaces: [WorkspaceID: Int] = [:]
        var panes: [PaneID: Int] = [:]
        for (command, chord) in services.shellBindings(prefixEnabled: prefixEnabled).activeAppShortcuts {
            guard chord.modifiers == hintModifiers, case let .character(key) = chord.key,
                  let digit = key.wholeNumberValue, (1...9).contains(digit) else { continue }
            switch command {
            case let .selectWorkspaceIndex(index):
                if orderedWorkspaces.indices.contains(index - 1) { workspaces[orderedWorkspaces[index - 1].id] = digit }
            case let .selectSessionIndex(scope, index):
                if numbered[scope] == nil { numbered[scope] = navigator.numberedPanes(scope, workspace: focusedWorkspace) }
                if let rows = numbered[scope], rows.indices.contains(index - 1) { panes[rows[index - 1]] = digit }
            case let .selectAgentIndex(index):
                if agents.indices.contains(index - 1) { panes[agents[index - 1].id] = digit }
            case let .selectTabIndex(index):
                if let tab = navigator.tab(at: index, from: model.focusedPane),
                   let id = navigator.representativePane(of: tab) { panes[id] = digit }
            default: break
            }
        }
        return (workspaces, panes)
    }

    private var selection: Binding<Set<SidebarItem>> {
        Binding {
            model.sidebarSelection.items(focused: model.focusedPane, draft: model.arrangement.focusedSplit.draftWorkspace)
        } set: { items in
            switch model.sidebarSelection.selectItems(items) {
            case let .draft(workspace): model.newTab(in: workspace)
            case let .pane(id): model.pick(id)
            case nil: break
            }
        }
    }

    /// Sends the move of an `onMove` drop on rows in Herdr order `order`.
    private func move<ID>(_ source: IndexSet, to destination: Int, in order: [ID], _ make: (ID, Int) -> SidebarMove) {
        guard source.count == 1, let index = source.first,
              let insertIndex = Reorder.insertIndex(source: index, destination: destination, count: order.count)
        else { return }
        model.apply(make(order[index], insertIndex))
    }

    private func expansion(of workspace: WorkspaceID) -> Binding<Bool> {
        Binding {
            !model.collapsedWorkspaces.contains(workspace)
        } set: { expanded in
            if expanded { model.collapsedWorkspaces.remove(workspace) } else { model.collapsedWorkspaces.insert(workspace) }
        }
    }
}

@MainActor @Observable
final class SidebarPreviews {
    enum Pending: Equatable {
        case show(PaneID), hide(PaneID)

        var delay: Duration {
            switch self {
            case .show: .milliseconds(600)
            case .hide: .milliseconds(300)
            }
        }
    }

    private(set) var pending: Pending?
    private(set) var visible: PaneID?
    private var pinned: PaneID?
    private var trackingMenu = false

    func hover(_ pane: PaneID, inside: Bool) {
        guard !trackingMenu, pinned == nil else { return }
        if inside {
            if visible == nil {
                pending = .show(pane)
            } else {
                pending = nil
                visible = pane
            }
        } else if pending == .show(pane) {
            pending = nil
        } else if visible == pane {
            // Allow the pointer to cross the gap between the row and the popover.
            pending = .hide(pane)
        }
    }

    func finish(_ action: Pending) {
        guard pending == action else { return }
        pending = nil
        switch action {
        case .show(let pane): visible = pane
        case .hide: visible = nil
        }
    }

    func dismiss(_ pane: PaneID) {
        guard visible == pane || pending == .show(pane) || pinned == pane else { return }
        reset()
    }

    func reset() {
        pending = nil
        visible = nil
        pinned = nil
    }

    func menuOpened() {
        reset()
        trackingMenu = true
    }

    func menuClosed() {
        trackingMenu = false
        if let pinned { visible = pinned }
    }

    func pin(_ pane: PaneID) {
        pending = nil
        pinned = pane
        if !trackingMenu { visible = pane }
    }
}

private struct SidebarPreviewEvents: View {
    let previews: SidebarPreviews

    var body: some View {
        let pending = previews.pending
        Color.clear
            .task(id: pending) {
                guard let pending else { return }
                try? await Task.sleep(for: pending.delay)
                guard !Task.isCancelled else { return }
                if case .show(let pane) = pending, NSEvent.pressedMouseButtons != 0 {
                    previews.dismiss(pane)
                } else {
                    previews.finish(pending)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                previews.menuOpened()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                previews.menuClosed()
            }
            .onDisappear {
                previews.reset()
                previews.menuClosed()
            }
    }
}

private struct SessionPreviewMenu: ViewModifier {
    @AppStorage(PreferenceKey.sessionPreviews) private var enabled = true
    let model: WindowModel
    let pane: Pane
    let tab: HerdrKit.Tab?

    func body(content: Content) -> some View {
        let available = enabled && pane.agentSession != nil
        let previews = model.sidebarPreviews
        let presented = Binding(
            get: { previews.visible == pane.id },
            set: { if !$0 { previews.dismiss(pane.id) } }
        )
        content
            .onHover { inside in
                if available && (!inside || NSEvent.pressedMouseButtons == 0) {
                    previews.hover(pane.id, inside: inside)
                }
            }
            .onChange(of: available) { if !available { previews.dismiss(pane.id) } }
            .onDisappear { previews.dismiss(pane.id) }
            .popover(isPresented: presented, arrowEdge: .trailing) {
                model.sessions?.sessionPreview(pane.id).id(pane.agentStatus)
                    .onHover { inside in
                        if previews.visible == pane.id { previews.hover(pane.id, inside: inside) }
                    }
            }
            .contextMenu {
                if available {
                    Button("Preview Session", systemImage: "eye") { previews.pin(pane.id) }
                }
                PaneMenu(model: model, pane: pane, tab: tab, isOnlyPaneOfTab: true)
            }
    }
}

private struct SidebarModifierHold: View {
    let model: WindowModel
    @Binding var visible: KeyChord.Modifiers
    @State private var held: KeyChord.Modifiers = []

    var body: some View {
        Color.clear
            .onModifierKeysChanged(mask: [.command, .control, .shift, .option]) { _, flags in
                guard model.window?.isKeyWindow == true else { return }
                var keys: KeyChord.Modifiers = []
                if flags.contains(.command) { keys.insert(.cmd) }
                if flags.contains(.control) { keys.insert(.ctrl) }
                if flags.contains(.shift) { keys.insert(.shift) }
                if flags.contains(.option) { keys.insert(.alt) }
                if keys.isDisjoint(with: [.ctrl, .cmd, .alt]) { keys = [] }
                held = keys
                if !visible.isEmpty { visible = keys }
            }
            .task(id: held.isEmpty) {
                guard !held.isEmpty else { return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, model.window?.isKeyWindow == true else { return }
                visible = held
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                guard note.object as? NSWindow === model.window else { return }
                held = []
                visible = []
            }
            .onDisappear {
                held = []
                visible = []
            }
    }
}

private struct WorkspaceHeader: View {
    let model: WindowModel
    let workspace: Workspace
    let panes: [Pane]
    @Binding var expanded: Bool
    let number: Int?
    @State private var hovered = false
    @FocusState private var foldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder private func title(_ name: String, path: WorkspacePath?) -> some View {
        if let path {
            HStack(spacing: 6) {
                Text(verbatim: name).foregroundStyle(Color.primary)
                ViewThatFits(in: .horizontal) {
                    ForEach(path.compactHints, id: \.self) { hint in
                        Text(verbatim: hint)
                    }
                }
                .font(.caption).fontWeight(.regular).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .truncationMode(.head)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(verbatim: path.directory))
        } else {
            Text(name)
        }
    }

    var body: some View {
        let activities = panes.map { model.activity(of: $0) }
        let waiting = activities.filter { $0 == .waitingOnUser }.count
        let done = activities.filter { $0 == .done }.count
        let name = workspace.label.isEmpty ? workspace.id.rawValue : workspace.label
        let path = WorkspacePath(directory: model.sessions?.workspaceDirectory(workspace.id))
        HStack {
            if model.sessions != nil && panes.isEmpty {
                Button {
                    model.showWorkspace(workspace.id)
                } label: {
                    title(name, path: path)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            } else {
                title(name, path: path).allowsHitTesting(model.sessions == nil)
                Spacer()
            }
            if let number { ShortcutNumber(digit: number) }
            if waiting > 0 {
                Label("\(waiting)", systemImage: "exclamationmark.bubble.fill")
                    .labelStyle(.titleAndIcon).foregroundStyle(.orange).font(.caption)
                    .help("\(waiting) waiting for input")
            }
            if done > 0 {
                Label("\(done)", systemImage: "checkmark")
                    .labelStyle(.titleAndIcon).foregroundStyle(.green).font(.caption)
                    .help("\(done) finished, not yet seen")
            }
            if model.sessions != nil {
                let showChevron = hovered || foldFocused || !expanded
                // Keep the button in the keyboard focus order while collapsing its space.
                HStack(spacing: showChevron ? nil : 0) {
                    Button(expanded ? "Collapse workspace" : "Expand workspace",
                           systemImage: expanded ? "chevron.down" : "chevron.forward") {
                        expanded.toggle()
                    }
                    .inlineIconButton()
                    .buttonStyle(.borderless)
                    .focused($foldFocused)
                    .fixedSize()
                    .frame(width: showChevron ? nil : 0, alignment: .trailing)
                    .opacity(showChevron ? 1 : 0)
                    .allowsHitTesting(showChevron)
                    Button("New Session", systemImage: "plus") { model.newTab(in: workspace.id) }
                        .inlineIconButton().buttonStyle(.borderless).help("New session")
                }
            }
        }
        // Section headers run to the column edge; the counts keep clear of it and of the overlay panel corner.
        .padding(.trailing, 6)
        .background {
            if model.arrangement.focusedSplit.draftWorkspace == nil, model.arrangement.focusedSplit.landingWorkspace == workspace.id {
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.2))
            }
        }
        .background {
            if let sessions = model.sessions {
                WorkspaceDrop(workspace: workspace.id, directory: path?.directory) { pane in
                    sessions.moveSession(pane, to: workspace.id, before: nil)
                    model.collapsedWorkspaces.remove(workspace.id)
                }
                .padding(.vertical, -3)
            }
        }
        .contentShape(.rect)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { hovered = inside }
        }
        .contextMenu { HerdrContextMenu(model: model, target: .workspace(workspace.id), workspace: workspace.id) }
    }
}

/// Makes the AppKit outline view behind the enclosing SwiftUI `List` refuse first responder; clicks still select rows.
/// Placed inside a row, since the outline view is an ancestor of its rows; `.focusable(false)` on the `List` does not
/// reach the outline view.
private struct ListFocusRefusal: NSViewRepresentable {
    let list: SidebarList

    func makeNSView(context: Context) -> NSView {
        let probe = Probe()
        probe.list = list
        return probe
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        weak var list: SidebarList?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var ancestor = superview
            while let view = ancestor, !(view is NSTableView) { ancestor = view.superview }
            guard let table = ancestor as? NSTableView else { return }
            list?.outline = table as? NSOutlineView
            table.refusesFirstResponder = true
            if window?.firstResponder === table { window?.makeFirstResponder(nil) }
        }
    }
}

private struct TabRows: View {
    let model: WindowModel
    let tab: HerdrKit.Tab
    let panes: [Pane]
    let snapshot: SessionSnapshot
    /// Shows a one-pane tab as the pane row alone.
    let collapses: Bool
    let occupancy: PaneOccupancy
    @State private var expanded = true

    var body: some View {
        content.onChange(of: model.focusedPane) { _, pane in
            if let pane, panes.contains(where: { $0.id == pane }) { expanded = true }
        }
    }

    @ViewBuilder private var content: some View {
        if collapses && panes.count == 1 {
            // Pane rows at the indentation of a section row; the subtitle names the tab.
            ForEach(panes) { pane in
                PaneRow(model: model, pane: pane, agent: snapshot.agent(in: pane.id), subtitle: tab.label,
                        presence: occupancy.presence(of: pane.id), slot: occupancy.slot(of: pane.id))
                    .id(pane.id).tag(SidebarItem.pane(pane.id))
                    .contextMenu { PaneMenu(model: model, pane: pane, tab: tab, isOnlyPaneOfTab: panes.count == 1) }
            }
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(panes) { pane in
                    PaneRow(model: model, pane: pane, agent: snapshot.agent(in: pane.id), subtitle: nil,
                        presence: occupancy.presence(of: pane.id), slot: occupancy.slot(of: pane.id))
                        .id(pane.id).tag(SidebarItem.pane(pane.id))
                        .contextMenu { PaneMenu(model: model, pane: pane, tab: tab, isOnlyPaneOfTab: panes.count == 1) }
                }
                .onMove { source, destination in
                    guard source.count == 1, let index = source.first,
                          let other = Reorder.swapTarget(source: index, destination: destination, in: panes.map(\.id))
                    else { return }
                    model.apply(.swap(panes[index].id, other))
                }
            } label: {
                Label { Text(tab.label) } icon: { Image(systemName: "rectangle.split.2x1") }
                    .contextMenu { HerdrContextMenu(model: model, target: .tab(tab.id), workspace: tab.workspaceID) }
            }
        }
    }

}

/// Context menu of a pane row in the sidebar or the dock: close for a multi-selection that holds the pane, else the
/// pane commands, plus the tab commands when the pane is the only one of its tab.
struct PaneMenu: View {
    let model: WindowModel
    let pane: Pane
    let tab: HerdrKit.Tab?
    @AppStorage(PreferenceKey.confirmArchive) private var confirmArchive = true
    let isOnlyPaneOfTab: Bool

    var body: some View {
        let targets = model.closeTargets(clicked: pane.id)
        if targets.count > 1 {
            let archiveTitle = HerdrTarget.archiveTitle(count: targets.count, confirm: confirmArchive)
            let title = model.sessions == nil ? "Close \(targets.count) Panes…" : archiveTitle
            Button(title, systemImage: model.sessions == nil ? "xmark" : "archivebox", role: .destructive) {
                model.requestClose(targets)
            }
        } else {
            Button("Open in New Split", systemImage: "rectangle.split.2x1") { model.openInNewSplit(pane.id) }
            Divider()
            HerdrContextMenu(model: model, target: .pane(pane.id), workspace: pane.workspaceID)
            if let tab, isOnlyPaneOfTab {
                if model.sessions == nil {
                    Divider()
                    Button("Rename Tab…") { model.beginRename(.tab(tab.id)) }
                    Button("Close Tab…") { model.requestClose([.tab(tab.id)]) }
                }
                MoveButtons(model: model, target: .tab(tab.id), noun: model.sessions == nil ? "Tab" : "Session")
            }
        }
    }
}

/// Rename, close, new tab, focus in Herdr and open in terminal for one entity.
struct HerdrContextMenu: View {
    let model: WindowModel
    let target: HerdrTarget
    let workspace: WorkspaceID
    @AppStorage(PreferenceKey.confirmArchive) private var confirmArchive = true
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    var body: some View {
        let bindings = model.sessions == nil ? nil : model.services.shellBindings(prefixEnabled: prefixEnabled)
        Button { model.beginRename(target) } label: {
            Label("Rename \(noun)…", systemImage: "pencil")
        }
        .keyboardShortcut(bindings?.shortcut(for: renameCommand))
        Button { model.newTab(in: workspace) } label: {
            Label(model.sessions == nil ? "New Tab" : "New Session", systemImage: "plus.square.on.square")
        }
        .keyboardShortcut(bindings?.shortcut(for: .newTab))
        MoveButtons(model: model, target: target, noun: noun)
        Divider()
        if let sessions = model.sessions {
            if case let .pane(id) = target {
                Button { model.openInTerminal(target) } label: {
                    Label("Open in Terminal", systemImage: "arrow.up.forward.app")
                }
                .keyboardShortcut(bindings?.shortcut(for: .openInTerminal))
                sessions.sessionMenu(id, bindings: bindings)
                Button { model.requestClose([target]) } label: {
                    Label(confirmArchive ? "Archive…" : "Archive", systemImage: "archivebox")
                }
                .keyboardShortcut(bindings?.shortcut(for: .closePane))
            } else {
                if let directory = sessions.workspaceDirectory(workspace) {
                    Button("Open in Finder", systemImage: "folder") { model.openInFinder(directory) }
                }
                Button { model.requestClose([target]) } label: {
                    Label("Close Workspace…", systemImage: "archivebox")
                }
                .keyboardShortcut(bindings?.shortcut(for: .closeWorkspace))
            }
        } else {
            Button("Focus in Herdr", systemImage: "scope") { model.focusInHerdr(target) }
            Button("Open in Terminal", systemImage: "arrow.up.forward.app") { model.openInTerminal(target) }
            Divider()
            Button("Close \(noun)…", systemImage: "xmark", role: .destructive) { model.requestClose([target]) }
        }
    }

    private var renameCommand: ShellCommand {
        switch target {
        case .workspace: .renameWorkspace
        case .tab: .renameTab
        case .pane: .renamePane
        }
    }

    private var noun: String {
        switch target {
        case .workspace: "Workspace"
        case .tab: "Tab"
        case .pane: model.sessions == nil ? "Pane" : "Session"
        }
    }
}

/// Divider, Move Up and Move Down for one entity, or nothing when it is the only one of its kind; a pane swaps places
/// with its neighbour in the split tree.
private struct MoveButtons: View {
    let model: WindowModel
    let target: HerdrTarget
    let noun: String
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    var body: some View {
        let up = model.plannedMove(target, by: -1), down = model.plannedMove(target, by: 1)
        if up != nil || down != nil {
            let bindings = model.sessions == nil ? nil : model.services.shellBindings(prefixEnabled: prefixEnabled)
            Divider()
            Button { model.apply(up) } label: {
                Label("Move \(noun) Up", systemImage: "arrow.up")
            }
            .keyboardShortcut(moveShortcut(-1, bindings: bindings))
            .disabled(up == nil)
            Button { model.apply(down) } label: {
                Label("Move \(noun) Down", systemImage: "arrow.down")
            }
            .keyboardShortcut(moveShortcut(1, bindings: bindings))
            .disabled(down == nil)
        }
    }

    private func moveShortcut(_ offset: Int, bindings: ShellKeyBindings?) -> KeyboardShortcut? {
        switch target {
        case .workspace: bindings?.shortcut(for: .moveWorkspace(offset: offset))
        case .tab: bindings?.shortcut(for: .moveTab(offset: offset))
        case .pane: nil
        }
    }
}

private struct SidebarRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            content
        }
        .padding(.vertical, 1)
    }
}

private struct SidebarRowText: View {
    let title: Text
    let detail: Text?
    var waiting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            title.lineLimit(1).fontWeight(waiting ? .semibold : .regular)
            if let detail {
                detail.font(.caption).lineLimit(1)
                    .foregroundStyle(waiting ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
        }
    }
}

struct PaneRow: View {
    let model: WindowModel
    let pane: Pane
    let agent: Agent?
    /// Secondary line prefix, e.g. the tab label when the tab row is collapsed into this row.
    let subtitle: String?
    /// Where this window or another one shows the pane; nil when no split does.
    var presence: PanePresence?
    /// Split of this window showing the pane, when the window has several.
    var slot: SplitSlot?
    var number: Int?
    @AppStorage(PreferenceKey.compactTerminalRows) private var compactTerminalRows = false

    var body: some View {
        let _ = Perf.event("PaneRow.body", .views)
        let activity = model.activity(of: pane)
        let compact = compactTerminalRows && activity == .shell
        SidebarRow {
            ActivityIcon(activity: activity, compact: compact)
            PaneRowText(pane: pane, agent: agent, subtitle: subtitle, activity: activity, compact: compact)
            Spacer(minLength: 0)
            OutdatedSettingsIcon(pane: pane.id)
            if let number { ShortcutNumber(digit: number) }
            PaneRowPlace(presence: presence, slot: slot)
        }
    }

    /// Row title (`SessionNavigator.title(of:agent:agents:)`).
    static func title(of pane: Pane, agent: Agent?, agents: AgentSupport) -> String {
        SessionNavigator.title(of: pane, agent: agent, agents: agents)
    }
}

/// Marks a session that runs with older settings. The context menu command that reloads the session has the same symbol.
package struct OutdatedSettingsIcon: View {
    package static let symbol = "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"

    let pane: PaneID
    @Environment(AppServices.self) private var services

    package var body: some View {
        if services.session.outdatedSettings.contains(pane) {
            Image(systemName: Self.symbol)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .accessibilityLabel("Uses older settings")
        }
    }
}

/// Title and subtitle of a pane row: the title, and below it the tab label (semibold, when given) followed by the
/// working directory of a shell or the agent kind and status. A compact row shows the title only.
struct PaneRowText: View {
    let pane: Pane
    let agent: Agent?
    /// Secondary line prefix, e.g. the tab label when the tab row is collapsed into this row.
    let subtitle: String?
    let activity: PaneActivity
    var compact = false
    @Environment(AppServices.self) private var services

    var body: some View {
        SidebarRowText(
            title: Text(PaneRow.title(of: pane, agent: agent, agents: services.agentSupport)),
            detail: compact ? nil : detail, waiting: activity == .waitingOnUser
        )
    }

    /// Subtitle with the name part (tab label) semibold and the remaining parts regular.
    private var detail: Text {
        var parts: [Text] = []
        if activity == .shell {
            if let cwd = pane.foregroundCWD ?? pane.cwd { parts.append(Text(verbatim: (cwd as NSString).abbreviatingWithTildeInPath)) }
        } else {
            if let kind = agent?.displayAgent ?? agent?.agent ?? pane.displayAgent ?? pane.agent { parts.append(Text(verbatim: kind.capitalized)) }
            let failed = services.signIn?.failedPanes.contains(pane.id) == true
            parts.append(failed ? Text("Sign-in required").foregroundStyle(.orange) : Text(ActivityIcon.label(activity)))
        }
        if let subtitle, !subtitle.isEmpty { parts.insert(Text(subtitle).fontWeight(.semibold), at: 0) }
        guard let first = parts.first else { return Text(verbatim: "") }
        return parts.dropFirst().reduce(first) { Text("\($0) · \($1)") }
    }
}

/// Trailing mark of a pane row: the split of this window showing the pane, or a window glyph when another window
/// shows it.
struct PaneRowPlace: View {
    let presence: PanePresence?
    let slot: SplitSlot?

    var body: some View {
        if let slot {
            SplitSlotGlyph(slot: slot)
                .foregroundStyle(.secondary)
                .help("Open in split \(slot.position + 1) of \(slot.count)")
                .accessibilityLabel("Open in split \(slot.position + 1) of \(slot.count)")
        } else if presence == .otherWindow {
            Image(systemName: "macwindow")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .help("Open in another window")
                .accessibilityLabel("Open in another window")
        }
    }
}

/// The splits of a window side by side, the one showing the pane filled.
/// Drawn from shapes, not `Canvas`: hierarchical styles such as `.secondary` do not reach `Canvas` drawing, so a
/// `Canvas` glyph vanished in the vibrant sidebar except on the emphasized selected row.
struct SplitSlotGlyph: View {
    let slot: SplitSlot

    var body: some View {
        let cell: CGFloat = 5
        let width = max(14, cell * CGFloat(slot.count) + 2)
        let segment = (width - 2) / CGFloat(slot.count)
        let shape = RoundedRectangle(cornerRadius: 2)
        ZStack(alignment: .topLeading) {
            vertical(at: 1 + segment * (CGFloat(slot.position) + 0.5), thickness: segment)
            // Dividers next to the filled segment would add a second layer on its edge, brighter than the rest.
            ForEach((1 ..< slot.count).filter { $0 != slot.position && $0 != slot.position + 1 }, id: \.self) { index in
                vertical(at: 0.5 + segment * CGFloat(index), thickness: 1)
            }
        }
        .frame(width: width, height: 10, alignment: .topLeading)
        .clipShape(shape)
        .overlay { shape.strokeBorder(lineWidth: 1) }
        .foregroundStyle(Color.secondary)
    }

    /// A vertical bar drawn as a stroke: the vibrant sidebar renders shape fills fainter than strokes, so a filled
    /// segment stood out less than the outline.
    private func vertical(at x: CGFloat, thickness: CGFloat) -> some View {
        Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: 10)) }
            .stroke(lineWidth: thickness)
    }
}

struct SessionReorderMotion: ViewModifier {
    let snapshot: SessionSnapshot?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previousIDs = Set<PaneID>()

    func body(content: Content) -> some View {
        let panes = snapshot?.panes ?? []
        let order = Dictionary(grouping: panes, by: \.workspaceID).mapValues { $0.map(\.id) }
        let ids = Set(panes.map(\.id))
        content
            // Session moves arrive outside an animated transaction. Leave insertions and archives alone.
            .transaction(value: order) { transaction in
                guard !reduceMotion, ids == previousIDs else { return }
                transaction.animation = .smooth
            }
            .onChange(of: ids, initial: true) { previousIDs = ids }
    }
}
