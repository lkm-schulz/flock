import AppKit

/// `ShellHost` over AppKit split view controllers: a sidebar item, and a nested split view controller with one item
/// per column. The system sidebar item carries the sidebar material, the collapse animation and the sidebar tracking
/// separator of the toolbar.
@MainActor
final class SplitShellController: NSSplitViewController, ShellHost {
    static let sidebarMinimum: CGFloat = 220
    static let sidebarIdeal: CGFloat = 270
    static let sidebarMaximum: CGFloat = 420
    /// Smallest width of a column whatever its content; the toolbar section of a split needs it for title, picker and
    /// buttons. Measured with `ChatHarness toolbar-shots`: the last section of a Claude pane (picker, four buttons, New
    /// Split) keeps about eight characters of its title; at 260 points items moved into the overflow menu.
    static let columnMinimum: CGFloat = 320
    /// Style of the dividers between columns, and their thickness, which window minimums count.
    static let columnDividerStyle: NSSplitView.DividerStyle = .thin
    static let columnDivider: CGFloat = {
        let view = NSSplitView()
        view.dividerStyle = columnDividerStyle
        return view.dividerThickness
    }()

    static func clamped(sidebarWidth: Double) -> CGFloat {
        min(max(CGFloat(sidebarWidth), sidebarMinimum), sidebarMaximum)
    }

    weak var delegate: ShellHostDelegate?
    var onWindow: ((NSWindow) -> Void)?
    private let sidebarItem: NSSplitViewItem
    private let detailItem: NSSplitViewItem
    private let columns: ColumnSplitController
    /// Collapse state `apply` last set; a differing state after a resize came from a divider drag.
    private var appliedCollapsed = false
    private var isApplying = false
    private var placedSidebar = false
    /// Expanded sidebar width of the latest `apply`.
    private var sidebarWidth = sidebarIdeal
    /// A user drag moved the sidebar divider since the last resize notification.
    private var draggedSidebar = false
    private var isPlacingSidebar = false

    init(sidebar: NSViewController, makeColumn: @escaping (UUID) -> NSViewController) {
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = Self.sidebarMinimum
        sidebarItem.maximumThickness = Self.sidebarMaximum
        sidebarItem.canCollapse = true
        // Above the column shares, so window resizes change the columns and the sidebar keeps its width.
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultLow.rawValue + 20)
        columns = ColumnSplitController(makeColumn: makeColumn)
        detailItem = NSSplitViewItem(viewController: columns)
        detailItem.minimumThickness = Self.columnMinimum
        super.init(nibName: nil, bundle: nil)
        columns.onDrag = { [weak self] index, left, right in
            self?.delegate?.shellHostDraggedDivider(index, leftWidth: left, rightWidth: right)
        }
        columns.onLayout = { [weak self] width in self?.delegate?.shellHostLaidOutColumns(width: width) }
        columns.onPlace = { [weak self] frames in self?.delegate?.shellHostPlacedColumns(frames) }
        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from nibs") }

    var viewController: NSViewController { self }
    var columnSplitView: NSSplitView { columns.splitView }
    var sidebarToggleTarget: AnyObject { self }

    func apply(_ layout: ShellLayout, animated: Bool) {
        isApplying = true
        defer { isApplying = false }
        sidebarWidth = Self.clamped(sidebarWidth: layout.sidebarWidth)
        if sidebarItem.isCollapsed != layout.sidebarCollapsed {
            if placedSidebar, !layout.sidebarCollapsed { resizeCollapsedSidebar() }
            appliedCollapsed = layout.sidebarCollapsed
            if animated {
                sidebarItem.animator().isCollapsed = layout.sidebarCollapsed
            } else {
                sidebarItem.isCollapsed = layout.sidebarCollapsed
            }
        } else if placedSidebar, !sidebarItem.isCollapsed, abs(shownSidebarWidth - sidebarWidth) >= 0.5 {
            // A width restored after the first placement moves the divider; the width of a drag is already in place.
            placeSidebar()
        }
        appliedCollapsed = layout.sidebarCollapsed
        // The detail holds every column at its minimum, so the sidebar divider cannot squeeze a column.
        let minimum = layout.columns.reduce(0) { $0 + $1.minimum }
            + Double(max(layout.columns.count - 1, 0)) * Double(Self.columnDivider)
        detailItem.minimumThickness = max(Self.columnMinimum, CGFloat(minimum))
        columns.apply(layout.columns)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // A representable controller gets no appearance calls before its window shows; a view reports the window.
        let observer = WindowObserverView { [weak self] window in self?.onWindow?(window) }
        view.addSubview(observer)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // The system item starts at its minimum; the sidebar opens at the layout width once the window has a width.
        // The window minimum counts the sidebar width (`WindowShell.minimumWidth`), so the window reaches it.
        guard !placedSidebar, view.bounds.width >= sidebarWidth + detailItem.minimumThickness else { return }
        placedSidebar = true
        if !sidebarItem.isCollapsed { placeSidebar() }
    }

    /// Width of the sidebar item in the split view; the item wraps the view of the sidebar controller.
    private var shownSidebarWidth: CGFloat { splitView.arrangedSubviews.first?.frame.width ?? 0 }

    /// `setPosition` asks the delegate to constrain the position like a drag does; the flag keeps it from counting as one.
    private func placeSidebar() {
        isPlacingSidebar = true
        defer { isPlacingSidebar = false }
        splitView.setPosition(sidebarWidth, ofDividerAt: 0)
    }

    /// AppKit expands a collapsed sidebar to the width the sidebar had when it collapsed, which the frame of the
    /// collapsed sidebar view keeps, and the expand animation overrides a `setPosition` made while the animation runs.
    /// A sidebar that collapsed at another width than the layout width (a window restored with the sidebar collapsed
    /// never showed the layout width) expands, takes the layout width and collapses again before the next display.
    /// A sidebar whose collapse animation still runs is skipped: the split view collapses the sidebar at the end of that
    /// animation whatever the item says meanwhile, so the item came out expanded over a collapsed split view, and the
    /// hover peek of AppKit then asserted (docs/design-rationale.md#sidebar-hover-peek-assertion). The sidebar in that
    /// animation started from the layout width, and the expand animation returns to it.
    private func resizeCollapsedSidebar() {
        guard let sidebar = splitView.arrangedSubviews.first, splitView.isSubviewCollapsed(sidebar),
              abs(sidebar.frame.width - sidebarWidth) >= 0.5
        else { return }
        sidebarItem.isCollapsed = false
        splitView.layoutSubtreeIfNeeded()
        placeSidebar()
        sidebarItem.isCollapsed = true
    }

    /// The toolbar button and the View menu ask the window model, which applies the `SidebarMode` setting.
    override func toggleSidebar(_ sender: Any?) {
        delegate?.shellHostToggledSidebar()
    }

    /// AppKit asks while the user drags the sidebar divider and from `setPosition` (as for the columns,
    /// `ColumnSplitController`).
    override func splitView(
        _ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        if dividerIndex == 0, !isPlacingSidebar { draggedSidebar = true }
        return proposedPosition
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        // The sidebar divider moves the detail, also where the column widths stay.
        columns.placeColumns()
        if draggedSidebar {
            draggedSidebar = false
            let width = shownSidebarWidth
            if !sidebarItem.isCollapsed, width >= Self.sidebarMinimum, abs(width - sidebarWidth) >= 0.5 {
                sidebarWidth = width
                delegate?.shellHostResizedSidebar(width: Double(width))
            }
        }
        guard !isApplying, sidebarItem.isCollapsed != appliedCollapsed else { return }
        appliedCollapsed = sidebarItem.isCollapsed
        delegate?.shellHostSidebarChanged(collapsed: sidebarItem.isCollapsed)
    }
}

/// Split view with a divider at half the opacity of the system separator, which stands out too much between columns of
/// the same background.
private final class ColumnSplitView: NSSplitView {
    private static let softSeparator = NSColor(name: nil) { appearance in
        var separator = NSColor.separatorColor
        appearance.performAsCurrentDrawingAppearance {
            separator = NSColor(cgColor: NSColor.separatorColor.cgColor) ?? separator
        }
        return separator.withAlphaComponent(separator.alphaComponent * 0.5)
    }

    override var dividerColor: NSColor { Self.softSeparator }
}

/// Side-by-side columns with thin dividers; widths follow the column weights, each column at least its minimum.
///
/// Each column but the last holds its share of the split view width through a constraint above the holding priority
/// and below the divider drag, so window and sidebar resizes keep the shares within the same layout pass, and a drag
/// still moves the dividers.
@MainActor
private final class ColumnSplitController: NSSplitViewController {
    var onDrag: ((Int, Double, Double) -> Void)?
    var onLayout: ((Double) -> Void)?
    var onPlace: (([UUID: CGRect]) -> Void)?
    private let makeColumn: (UUID) -> NSViewController
    private var shown: [ShellLayout.Column] = []
    private var items: [UUID: NSSplitViewItem] = [:]
    private var shares: [NSLayoutConstraint] = []
    /// Divider that a drag moved since the last resize report.
    private var draggedDivider: Int?

    init(makeColumn: @escaping (UUID) -> NSViewController) {
        self.makeColumn = makeColumn
        super.init(nibName: nil, bundle: nil)
        // `NSSplitViewController` raises an exception on load when a replaced split view is not vertical yet.
        let columns = ColumnSplitView()
        columns.isVertical = true
        columns.dividerStyle = SplitShellController.columnDividerStyle
        splitView = columns
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from nibs") }

    func apply(_ columns: [ShellLayout.Column]) {
        let ids = columns.map(\.id)
        let changedItems = ids != shown.map(\.id)
        if changedItems {
            for item in splitViewItems where !ids.contains(where: { items[$0] === item }) {
                removeSplitViewItem(item)
            }
            items = items.filter { ids.contains($0.key) }
            for (index, id) in ids.enumerated() {
                let item = items[id] ?? makeItem(id)
                if let current = splitViewItems.firstIndex(of: item) {
                    if current != index {
                        removeSplitViewItem(item)
                        insertSplitViewItem(item, at: index)
                    }
                } else {
                    insertSplitViewItem(item, at: index)
                }
            }
        }
        for (id, column) in zip(ids, columns) where items[id]?.minimumThickness != CGFloat(column.minimum) {
            items[id]?.minimumThickness = CGFloat(column.minimum)
        }
        guard changedItems || columns.map(\.weight) != shown.map(\.weight) else {
            shown = columns
            return
        }
        shown = columns
        constrainShares()
    }

    private func makeItem(_ id: UUID) -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: makeColumn(id))
        item.minimumThickness = SplitShellController.columnMinimum
        items[id] = item
        return item
    }

    private func constrainShares() {
        NSLayoutConstraint.deactivate(shares)
        shares = []
        guard shown.count > 1 else { return }
        let total = shown.reduce(0) { $0 + $1.weight }
        let dividers = CGFloat(shown.count - 1) * SplitShellController.columnDivider
        for (item, column) in zip(splitViewItems, shown).dropLast() {
            let share = column.weight / total
            let constraint = item.viewController.view.widthAnchor.constraint(
                equalTo: splitView.widthAnchor, multiplier: share, constant: -dividers * share
            )
            constraint.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultLow.rawValue + 11)
            shares.append(constraint)
        }
        NSLayoutConstraint.activate(shares)
    }

    /// AppKit asks while the user drags a divider and from `setPosition`, which the shell never calls on the columns;
    /// window and sidebar resizes never ask.
    /// The position stays between the minimums of the two columns beside the divider, and the shares of these two
    /// columns move to it before the layout pass of the drag. With the earlier shares, the column without share (the
    /// last) took up the difference until the weights of the drag came back from the model, and jumped back and forth.
    /// `NSSplitViewController` does not implement this delegate method, so there is no super call.
    override func splitView(
        _ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        let columns = splitView.arrangedSubviews
        guard shown.indices.contains(dividerIndex + 1), columns.count == shown.count else { return proposedPosition }
        let divider = Double(splitView.dividerThickness)
        let left = columns[dividerIndex].frame, right = columns[dividerIndex + 1].frame
        var start = Double(left.minX), pairWidth = Double(right.maxX - left.minX) - divider
        // The share constraints place the edges before rounding to pixels. Where the frames follow the shares (no column
        // held at its minimum), the pair keeps that exact summed width, so no other column changes its rounding.
        let total = shown.reduce(0) { $0 + $1.weight }
        let available = Double(splitView.bounds.width) - Double(shown.count - 1) * divider
        let shareStart = shown[..<dividerIndex].reduce(0) { $0 + available * $1.weight / total + divider }
        let sharePair = available * (shown[dividerIndex].weight + shown[dividerIndex + 1].weight) / total
        if abs(shareStart - start) < 1, abs(sharePair - pairWidth) < 1 {
            start = shareStart
            pairWidth = sharePair
        }
        let lowest = start + shown[dividerIndex].minimum, highest = start + pairWidth - shown[dividerIndex + 1].minimum
        let position = lowest <= highest ? min(max(Double(proposedPosition), lowest), highest) : Double(left.maxX)
        guard abs(position - Double(left.maxX)) >= 0.5 else { return CGFloat(position) }
        draggedDivider = dividerIndex
        // The weights `SplitLayout.dragDivider` writes back: the pair keeps its summed weight, the other weights stay.
        let pair = shown[dividerIndex].weight + shown[dividerIndex + 1].weight
        shown[dividerIndex].weight = pair * (position - start) / pairWidth
        shown[dividerIndex + 1].weight = pair - shown[dividerIndex].weight
        constrainShares()
        return CGFloat(position)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Inserted and removed columns get their frames in this layout pass, after the resize notification.
        placeColumns()
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        onLayout?(Double(splitView.bounds.width))
        placeColumns()
        // Window and sidebar resizes name a divider in the notification as well; only a position that AppKit
        // constrained for a divider drag marks a resize as the user's, and the weights of the other columns stay.
        guard let index = draggedDivider else { return }
        draggedDivider = nil
        let columns = splitView.arrangedSubviews
        guard columns.indices.contains(index + 1) else { return }
        onDrag?(index, Double(columns[index].frame.width), Double(columns[index + 1].frame.width))
    }

    /// Reports the column frames in top-left window content coordinates (`ShellHostDelegate.shellHostPlacedColumns`).
    func placeColumns() {
        guard let content = view.window?.contentView else { return }
        var frames: [UUID: CGRect] = [:]
        for (id, item) in items {
            let column = item.viewController.view
            var frame = content.convert(column.convert(column.bounds, to: nil), from: nil)
            if !content.isFlipped { frame.origin.y = content.bounds.height - frame.maxY }
            frames[id] = frame
        }
        onPlace?(frames)
    }

    /// Only the outer controller has a sidebar; the responder chain reaches this controller first from a split.
    override func toggleSidebar(_ sender: Any?) {
        parent?.tryToPerform(#selector(NSSplitViewController.toggleSidebar(_:)), with: sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSSplitViewController.toggleSidebar(_:)), let parent = parent as? NSSplitViewController {
            return parent.validateUserInterfaceItem(item)
        }
        return super.validateUserInterfaceItem(item)
    }
}

/// Zero-size view that reports each window it moves into.
private final class WindowObserverView: NSView {
    private let onWindow: (NSWindow) -> Void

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
