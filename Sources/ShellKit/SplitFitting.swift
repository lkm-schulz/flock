import CoreGraphics
import Foundation

/// Width bookkeeping of the visible splits of a layout, in points. `minimum` gives the narrowest width the content of
/// a split lays out in without overflow (chat or terminal, per the window).
public extension SplitLayout {
    /// Narrowest detail width that shows every visible split at its minimum, dividers included.
    /// Zoomed, only the focused split counts.
    func minimumWidth(divider: Double, minimum: (Split) -> Double) -> Double {
        let splits = visibleSplits
        return splits.reduce(0) { $0 + minimum($1) } + Double(splits.count - 1) * divider
    }
}

/// How a window makes room for wider content: keep its frame, grow, or have no room on its screen.
public enum WindowGrowth: Equatable, Sendable {
    /// The window is wide enough already.
    case fits
    /// The window grows to this frame, which lies within the visible screen frame.
    case grow(to: CGRect)
    /// The visible screen frame is narrower than the width needed; `widest` is the window grown to the full width of the
    /// visible frame, for callers that grow as far as the screen allows. A window at least as wide as the visible frame
    /// keeps its frame: the window never grows past the screen.
    case noRoom(widest: CGRect)

    /// Growth of a window at `frame` that needs `width` points on a screen whose visible frame is `visible`. The window
    /// grows to the right while the visible frame has room there, and else as far left as needed; its height and vertical
    /// position stay. A window partly outside the visible frame is moved inside it.
    public init(frame: CGRect, width: Double, visible: CGRect) {
        guard width > frame.width else {
            self = .fits
            return
        }
        guard width <= visible.width else {
            self = .noRoom(widest: frame.width >= visible.width
                ? frame
                : CGRect(x: visible.minX, y: frame.minY, width: visible.width, height: frame.height))
            return
        }
        let x = min(max(frame.minX, visible.minX), visible.maxX - width)
        self = .grow(to: CGRect(x: x, y: frame.minY, width: width, height: frame.height))
    }
}

/// Width of a window beside its split columns, and the room the window has for the split columns on its screen.
///
/// The width beside the split columns follows from the sidebar mode, not from a measured layout: a layout measured
/// while the window or the sidebar column changes width reports widths of different moments, and a growth computed from
/// them overshoots.
public struct WindowRoom: Equatable, Sendable {
    /// Width outside the columns. Each dock is already included in the minimum of the corresponding split.
    public let chrome: Double

    public init(sidebar: SidebarMode, sidebarWidth: Double) {
        chrome = sidebar.isCollapsed ? 0 : sidebarWidth
    }

    /// AppKit keeps divider widths fixed when the columns must share less than their combined minimum.
    public static func columnScale(minimum: Double, floor: Double, dividers: Double) -> Double {
        guard minimum > floor, minimum > dividers else { return 1 }
        return max(0, floor - dividers) / (minimum - dividers)
    }

    /// Growth of a window at `frame` whose split columns need `minimum` points together, on a screen whose visible
    /// frame is `visible`.
    public func growth(frame: CGRect, minimum: Double, visible: CGRect) -> WindowGrowth {
        WindowGrowth(frame: frame, width: (chrome + minimum).rounded(.up), visible: visible)
    }

    /// Width the split columns hold the window to: `minimum`, but at most the visible screen width beside a sidebar
    /// column `sidebar` points wide. The window then never needs more width than its screen has, the sidebar column never
    /// gets less than its width, and the splits share the remaining width below their minimums.
    public static func detailFloor(minimum: Double, visible: CGRect, sidebar: Double) -> Double {
        min(minimum, max(0, visible.width - sidebar))
    }
}
