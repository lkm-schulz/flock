import AppKit

/// Layout the shell host shows: the sidebar collapsed or not, its expanded width, and the visible splits left to right.
struct ShellLayout: Equatable {
    struct Column: Equatable {
        var id: UUID
        /// Relative width; columns share the width in proportion to their weights.
        var weight: Double
        /// Narrowest width in points; a column never gets less, whatever its weight.
        var minimum: Double
    }

    var sidebarCollapsed: Bool
    /// Width of the expanded sidebar in points; the host clamps it to the sidebar minimum and maximum.
    var sidebarWidth: Double
    var columns: [Column]
}

/// Reports of user actions on the shell host.
@MainActor
protocol ShellHostDelegate: AnyObject {
    /// The sidebar toggle (toolbar button, View menu) was used.
    func shellHostToggledSidebar()
    /// The user dragged the sidebar divider until the sidebar collapsed (`collapsed`) or expanded.
    func shellHostSidebarChanged(collapsed: Bool)
    /// The user dragged the sidebar divider of the expanded sidebar to `width`. Window resizes and collapsing report
    /// none.
    func shellHostResizedSidebar(width: Double)
    /// The user dragged divider `index` between splits (between shown columns `index` and `index + 1`); widths of
    /// these two columns. Window and sidebar resizes report none.
    func shellHostDraggedDivider(_ index: Int, leftWidth: Double, rightWidth: Double)
    /// The columns were laid out `width` points wide together, dividers included, after any resize.
    func shellHostLaidOutColumns(width: Double)
    /// Frame of each shown column in the coordinates of the window content view with the origin top left (the global
    /// space of the SwiftUI window content), after any layout that may have moved a column.
    func shellHostPlacedColumns(_ frames: [UUID: CGRect])
}

/// Window content of sidebar and side-by-side splits (Mail style).
///
/// Contract: `viewController` is the root content controller of one window. `apply` shows exactly the columns of the
/// layout, in order, reusing the content of a column whose ID stays; the content of a new column comes from the
/// column factory the host was made with. The expanded sidebar keeps the layout width. Column widths follow the
/// weights, also while the window or sidebar resizes, but no column gets less than its minimum. User actions reach `delegate` only, and `apply` never reports
/// one; the width of the columns together and the frame of each column reach `delegate` after every resize, also one
/// `apply` caused.
@MainActor
protocol ShellHost: AnyObject {
    var viewController: NSViewController { get }
    /// Split view holding the columns; toolbar separators track its dividers.
    var columnSplitView: NSSplitView { get }
    /// Target of the sidebar toggle in the toolbar.
    var sidebarToggleTarget: AnyObject { get }
    var delegate: ShellHostDelegate? { get set }
    /// Called with the window each time the content moves into one.
    var onWindow: ((NSWindow) -> Void)? { get set }
    func apply(_ layout: ShellLayout, animated: Bool)
}
