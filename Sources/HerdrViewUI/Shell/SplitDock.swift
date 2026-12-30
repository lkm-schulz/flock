import AppKit
import HerdrKit
import PerfKit
import ShellKit
import SwiftUI
import UniformTypeIdentifiers

/// Collapsed sidebar of one split (sidebar mode `.dock`): a status strip at the leading edge below the toolbar, and a
/// floating Liquid Glass dock of pane rows over the split.
///
/// The strip shows one dash per pane in expanded workspaces, in sidebar order, workspaces apart by a gap: a Claude pane as a capsule in its
/// status color, an agent pane of unknown status as a short gray dash, a shell as a thin gray dash, the pane of this
/// split wider and thicker. The dock opens over the
/// split when the pane of the split changes or the pointer rests on the strip (`SplitReveals`), and hides the strip
/// while open. A click on a row shows the pane in this split.
///
/// Contract: `SplitDock.inset` is the width of the strip: the leading inset of a terminal split while the strip shows.
/// Chat splits take no inset; the strip floats over the chat side margin (`ChatView.sideMargin`), which is wider.
struct SplitDock: View {
    /// Width of the strip, and the leading inset of a terminal split.
    static let inset: CGFloat = 12
    /// Distance of strip and dock from the toolbar.
    fileprivate static let top: CGFloat = 6
    fileprivate static let dockLeading: CGFloat = 4
    fileprivate static let dockWidth: CGFloat = 216
    fileprivate static let dockRadius: CGFloat = 16
    fileprivate static let dockPadding: CGFloat = 6
    /// Height of a pane row with title and subtitle.
    fileprivate static let rowHeight: CGFloat = 40
    /// Height of a compact terminal row (setting `compactTerminalRows`): title only.
    fileprivate static let compactRowHeight: CGFloat = 28
    fileprivate static let headerHeight: CGFloat = 24
    fileprivate static let iconSize: CGFloat = 22
    /// Duration of the dock closing; `ChatHarness` slows the dock down for frame captures.
    static var seconds = 0.38
    /// Smallest height of the hover target of the strip; the marks of a few panes alone are a target hard to rest on.
    fileprivate static let hoverHeight: CGFloat = 44

    /// Opening is faster than closing (two thirds of `seconds`, `snappy`), so the dock shows within a frame or two
    /// of the hover delay; closing keeps the slower, softer curve.
    fileprivate static func animation(opening: Bool) -> Animation {
        opening ? .snappy(duration: seconds * 2 / 3) : .smooth(duration: seconds)
    }

    /// Whether the row of a pane with `activity` shows the title only, as in the sidebar list.
    fileprivate static func isCompact(_ activity: PaneActivity, compactTerminalRows: Bool) -> Bool {
        compactTerminalRows && activity == .shell
    }

    let model: WindowModel
    let split: Split
    @Environment(AppServices.self) private var services

    var body: some View {
        let _ = Perf.event("SplitDock.body", .views)
        let groups = DockGroup.groups(services.session.snapshot, collapsed: model.collapsedWorkspaces, includeEmpty: model.sessions != nil)
        let visible = groups.filter { !$0.tabs.isEmpty }
        let open = model.reveals.isShown(split.id)
        let workspace = model.reveals.workspaceOnly(split.id) ? split.pane.flatMap { services.session.snapshot.pane($0)?.workspaceID } : nil
        let panelGroups = workspace.map { id in groups.filter { $0.workspace.id == id } } ?? groups
        ZStack(alignment: .topLeading) {
            StatusStrip(model: model, groups: visible, shown: split.pane)
                .frame(width: Self.inset)
                .padding(.top, Self.top)
                .frame(minHeight: Self.hoverHeight, alignment: .top)
                .contentShape(.rect)
                .onHover { inside in model.updateReveal { $0.dockHovered(split.id, inside, at: $1) } }
                .opacity(open ? 0 : 1)
                .animation(Self.animation(opening: open), value: open)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Panes")
                .accessibilityValue(statusSummary(visible))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { model.updateReveal { $0.navigated(split.id, at: $1) } }
            GeometryReader { proxy in
                // Only the clamped extent reaches the panel, so a column resize that keeps it re-renders no row.
                DockPanel(
                    model: model, split: split, groups: panelGroups,
                    width: max(0, min(Self.dockWidth, proxy.size.width - 16)),
                    maxHeight: max(0, proxy.size.height - Self.top - 8)
                )
                    .padding(.leading, Self.dockLeading)
                    .padding(.top, Self.top)
                    .opacity(open ? 1 : 0)
                    .scaleEffect(open ? 1 : 0.97, anchor: .topLeading)
                    .offset(x: open ? 0 : -10)
                    .animation(Self.animation(opening: open), value: open)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
            }
        }
    }
}

extension SplitDock {
    /// Each visible pane as its title and status in strip order, the pane of this split marked.
    private func statusSummary(_ groups: [DockGroup]) -> String {
        let navigator = SessionNavigator(services.session.snapshot, agents: services.agentSupport)
        return groups.flatMap(\.panes).map { pane in
            let status = "\(navigator.title(of: pane)), \(ActivityIcon.label(model.activity(of: pane)))"
            return pane.id == split.pane ? "\(status), in this split" : status
        }
        .joined(separator: "; ")
    }
}

/// One dash per visible pane, with a gap between expanded workspaces.
private struct StatusStrip: View {
    let model: WindowModel
    let groups: [DockGroup]
    let shown: PaneID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(groups.enumerated()), id: \.element.workspace.id) { index, group in
                if index > 0 { Color.clear.frame(height: 4) }
                ForEach(group.panes) { pane in
                    StatusMark(activity: model.activity(of: pane), isShown: pane.id == shown)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Dash of a pane, anchored to the leading edge of the strip: a 6x3pt capsule in the status color for a Claude pane, a
/// 3x3pt gray dash for an agent of unknown status, a 6x1.5pt dash in secondary gray at 60% for a shell. The pane of
/// this split is drawn wider (12pt) and thicker (12x4pt; a shell 12x2pt at full opacity).
private struct StatusMark: View {
    let activity: PaneActivity
    let isShown: Bool

    var body: some View {
        let isShell = activity == .shell
        let isUnknown = activity == .unknown
        let width: CGFloat = isShown ? 12 : (isUnknown ? 3 : 6)
        let height: CGFloat = isShell ? (isShown ? 2 : 1.5) : (isShown ? 4 : 3)
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(isShell ? AnyShapeStyle(.secondary.opacity(isShown ? 1 : 0.6)) : AnyShapeStyle(color))
            .frame(width: width, height: height)
    }

    private var color: Color {
        switch activity {
        case .waitingOnUser: .orange
        case .working: .blue
        case .done: .green
        case .idle, .paused, .shell, .unknown: Self.idle
        }
    }

    /// Gray of an idle Claude pane: lighter than the secondary label, so status colors stand out.
    private static let idle = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.39, green: 0.39, blue: 0.4, alpha: 1)
            : NSColor(srgbRed: 0.68, green: 0.68, blue: 0.7, alpha: 1)
    })
}

/// Floating panel of pane rows under workspace headers, capped by the split height (the panel scrolls).
private struct DockPanel: View {
    let model: WindowModel
    let split: Split
    let groups: [DockGroup]
    let width: CGFloat
    /// Tallest height of the panel: the split height below the toolbar, less the margins.
    let maxHeight: CGFloat
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.compactTerminalRows) private var compactTerminalRows = false

    var body: some View {
        let snapshot = services.session.snapshot
        let occupancy = PaneOccupancy(layout: model.arrangement, others: services.windows.layouts(excluding: model))
        let shape = RoundedRectangle(cornerRadius: SplitDock.dockRadius, style: .continuous)
        let height = groups.reduce(2 * SplitDock.dockPadding) {
            $0 + SplitDock.headerHeight + $1.panes.reduce(0) { height, pane in
                let compact = SplitDock.isCompact(model.activity(of: pane), compactTerminalRows: compactTerminalRows)
                return height + (compact ? SplitDock.compactRowHeight : SplitDock.rowHeight)
            }
        }
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.workspace.id) { group in
                        DockHeader(model: model, workspace: group.workspace)
                        ForEach(group.tabs, id: \.tab.id) { tab, panes in
                            ForEach(panes) { pane in
                                DockRow(model: model, split: split.id, pane: pane, tab: tab,
                                        isOnlyPaneOfTab: panes.count == 1, agent: snapshot.agent(in: pane.id),
                                        isSelected: pane.id == split.pane, presence: occupancy.presence(of: pane.id),
                                        slot: occupancy.slot(of: pane.id))
                                    .id(pane.id)
                            }
                        }
                    }
                }
                .modifier(SessionReorderMotion(snapshot: model.sessions == nil ? nil : snapshot))
                .padding(.vertical, SplitDock.dockPadding)
            }
            .scrollIndicators(.never)
            .frame(width: width)
            .frame(maxHeight: min(height, maxHeight))
            .clipShape(shape)
            .contentShape(shape)
            .glassEffect(.regular, in: shape)
            .background { DockShadow(shape: shape) }
            .onHover { inside in model.updateReveal { $0.dockHovered(split.id, inside, at: $1) } }
            .onChange(of: groups.map(\.workspace.id)) {
                if let pane = split.pane { proxy.scrollTo(pane) }
            }
            .onChange(of: split.pane) { _, pane in
                guard let pane else { return }
                // A nil anchor scrolls the minimum distance, and not at all while the row is visible.
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(pane) }
            }
        }
    }
}

/// A collapsed workspace keeps a header in the panel and contributes no tabs to the strip.
private struct DockGroup {
    let workspace: Workspace
    let tabs: [(tab: HerdrKit.Tab, panes: [Pane])]

    var panes: [Pane] { tabs.flatMap(\.panes) }

    static func groups(_ snapshot: SessionSnapshot, collapsed: Set<WorkspaceID>, includeEmpty: Bool) -> [DockGroup] {
        snapshot.orderedWorkspaces.compactMap { workspace in
            let tabs = snapshot.tabs(in: workspace.id).map { (tab: $0, panes: snapshot.panes(in: $0.id)) }
                .filter { !$0.panes.isEmpty }
            guard includeEmpty || !tabs.isEmpty else { return nil }
            return DockGroup(workspace: workspace, tabs: collapsed.contains(workspace.id) ? [] : tabs)
        }
    }
}

private struct DockHeader: View {
    let model: WindowModel
    let workspace: Workspace

    var body: some View {
        let collapsed = model.collapsedWorkspaces.contains(workspace.id)
        Button {
            model.toggleCollapse(workspace.id)
        } label: {
            HStack {
                Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                    .accessibilityHidden(true)
                Text(workspace.label.isEmpty ? workspace.id.rawValue : workspace.label)
                    .lineLimit(1)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: SplitDock.headerHeight, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        .contextMenu { HerdrContextMenu(model: model, target: .workspace(workspace.id), workspace: workspace.id) }
        .modifier(DockReorder(model: model, workspace: workspace.id, pane: nil))
    }
}

private struct DockRow: View {
    let model: WindowModel
    let split: UUID
    let pane: Pane
    let tab: HerdrKit.Tab
    let isOnlyPaneOfTab: Bool
    let agent: Agent?
    let isSelected: Bool
    let presence: PanePresence?
    let slot: SplitSlot?
    @AppStorage(PreferenceKey.compactTerminalRows) private var compactTerminalRows = false
    @Environment(AppServices.self) private var services

    var body: some View {
        let _ = Perf.event("DockRow.body", .views)
        let activity = model.activity(of: pane)
        let compact = SplitDock.isCompact(activity, compactTerminalRows: compactTerminalRows)
        HStack(spacing: 8) {
            ActivityIcon(activity: activity, compact: compact, showsHelp: false)
                .font(.system(size: 14))
                .frame(width: SplitDock.iconSize, height: SplitDock.iconSize)
            // Every pane is a row of its own, so the subtitle always names the tab, as for a one-pane tab in the
            // sidebar list.
            PaneRowText(pane: pane, agent: agent, subtitle: tab.label, activity: activity, compact: compact)
            Spacer(minLength: 0)
            PaneRowPlace(presence: presence, slot: slot)
        }
        .padding(.leading, 4).padding(.trailing, 8)
        .frame(height: compact ? SplitDock.compactRowHeight : SplitDock.rowHeight)
        .background {
            if isSelected {
                // Concentric with the dock: the dock radius less the inset.
                RoundedRectangle(cornerRadius: SplitDock.dockRadius - SplitDock.dockPadding, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
            }
        }
        .padding(.horizontal, SplitDock.dockPadding)
        .contentShape(.rect)
        .onTapGesture { model.dockClicked(pane.id, in: split) }
        .contextMenu { PaneMenu(model: model, pane: pane, tab: tab, isOnlyPaneOfTab: isOnlyPaneOfTab) }
        .modifier(DockReorder(model: model, workspace: pane.workspaceID, pane: pane.id))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PaneRow.title(of: pane, agent: agent, agents: services.agentSupport))
        .accessibilityValue(ActivityIcon.label(activity))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.dockClicked(pane.id, in: split) }
    }
}

enum DockDrag: Codable, Transferable {
    static let type = UTType(exportedAs: "dev.flock.workspace")
    case workspace(WorkspaceID)
    case session(SessionDrag)

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
        ProxyRepresentation(importing: { (drag: SessionDrag) in DockDrag.session(drag) })
    }
}

private struct DockReorder: ViewModifier {
    let model: WindowModel
    let workspace: WorkspaceID
    let pane: PaneID?
    @State private var targeted = false

    func body(content: Content) -> some View {
        if model.sessions != nil {
            Group {
                if let pane {
                    content.draggable(SessionDrag(pane: pane, workspace: workspace))
                } else {
                    content.draggable(DockDrag.workspace(workspace))
                }
            }
            .dragConfiguration(DragConfiguration(allowMove: true))
            .background(targeted ? Color.accentColor.opacity(0.2) : .clear)
            .dropDestination(for: DockDrag.self) { items, _ in
                guard items.count == 1, let item = items.first else { return }
                move(item)
            }
            .dropConfiguration { _ in DropConfiguration(operation: .move) }
            .onDropSessionUpdated { session in
                targeted = session.phase == .entering || session.phase == .active
            }
        } else {
            content
        }
    }

    private func move(_ item: DockDrag) {
        let snapshot = model.services.session.snapshot
        switch item {
        case let .workspace(source):
            let order = snapshot.orderedWorkspaces.map(\.id)
            guard let index = Reorder.insertIndex(moving: source, onto: workspace, in: order) else { return }
            model.apply(.workspace(source, insertIndex: index))
        case let .session(drag):
            switch SessionDrop(pane: drag.pane, from: drag.workspace, to: workspace, onto: pane, in: snapshot) {
            case let .move(destination, before):
                model.sessions?.moveSession(drag.pane, to: destination, before: before)
                model.collapsedWorkspaces.remove(destination)
            case let .reorder(tab, index):
                model.apply(.tab(tab, insertIndex: index))
            case nil: break
            }
        }
    }
}

/// Shadow of the dock outside its shape only; the glass is translucent, so a shadow-casting fill under it would
/// show through.
private struct DockShadow<S: Shape>: View {
    let shape: S

    var body: some View {
        shape.fill(.black)
            .shadow(color: .black.opacity(0.3), radius: 22, y: 9)
            .mask {
                Rectangle().padding(-80)
                    .overlay { shape.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .allowsHitTesting(false)
    }
}
