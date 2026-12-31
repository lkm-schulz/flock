import Foundation

/// A window as Relaunch saves it for the next launch: split layout and sidebar.
public struct RelaunchWindow: Codable, Equatable, Sendable {
    public var layout: SplitLayout
    public var sidebarCollapsed: Bool
    /// Width of the expanded sidebar in points.
    public var sidebarWidth: Double

    public init(layout: SplitLayout, sidebarCollapsed: Bool, sidebarWidth: Double) {
        self.layout = layout
        self.sidebarCollapsed = sidebarCollapsed
        self.sidebarWidth = sidebarWidth
    }
}

/// Where a saved window goes on the next launch.
public enum RelaunchPlacement: Equatable, Sendable {
    /// Into the open window with this ID.
    case adopt(RelaunchWindow, window: UUID)
    case newWindow(RelaunchWindow)
}

/// Windows saved by Relaunch, reopened by the next launch when macOS restored no window state.
///
/// macOS discards the window state of an app quit after its bundle was replaced, unless the quit keeps windows; the
/// keep-windows override of Relaunch does not reliably prevent that (docs/design-rationale.md).
public enum RelaunchWindows {
    /// Saved windows, front to back, fill the replaceable windows of the new launch, front to back; the rest open as new
    /// windows in saved order.
    public static func place(_ saved: [RelaunchWindow], replaceable: [UUID]) -> [RelaunchPlacement] {
        saved.enumerated().map { index, window in
            index < replaceable.count ? .adopt(window, window: replaceable[index]) : .newWindow(window)
        }
    }

    public static func encode(_ windows: [RelaunchWindow]) throws -> Data { try JSONEncoder().encode(windows) }

    /// Nil when `data` is not a saved window list.
    public static func decode(_ data: Data) -> [RelaunchWindow]? { try? JSONDecoder().decode([RelaunchWindow].self, from: data) }
}
