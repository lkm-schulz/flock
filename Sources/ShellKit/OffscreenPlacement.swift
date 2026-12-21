import Foundation

/// Placement of dev-build windows away from the screens of the user, for live checks run by agents.
/// Dev builds hide their windows by default, because agents launch them while the user works;
/// `HERDR_VIEW_OFFSCREEN=0` shows them. A release build never hides its windows.
public enum OffscreenPlacement {
    public static let environmentKey = "HERDR_VIEW_OFFSCREEN"

    /// True for a dev build unless launched with `HERDR_VIEW_OFFSCREEN=0`.
    public static func isRequested(channel: AppChannel, environment: [String: String]) -> Bool {
        channel == .dev && environment[environmentKey] != "0"
    }

    /// Origin that puts a window of `size` below the union of `screens` (frames in global bottom-left coordinates),
    /// with `margin` points between the window top edge and the lowest screen edge.
    /// AppKit keeps the title bar of a titled window on a screen, so the window ends up as a strip at the bottom edge
    /// of the lowest screen; the window level hides that strip.
    public static func parkingOrigin(for size: CGSize, screens: [CGRect], margin: CGFloat = 200) -> CGPoint {
        let minX = screens.map(\.origin.x).min() ?? 0
        let minY = screens.map(\.origin.y).min() ?? 0
        return CGPoint(x: minX, y: minY - size.height - margin)
    }
}
