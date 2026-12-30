import Foundation

/// Placement of `ChatHarness` windows away from the screens of the user, because agents run probes while the user works.
public enum OffscreenPlacement {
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
