import AgentKit
import AppKit

/// A titled window keeps its frame on the screen; the probes size the window independent of the display.
final class UnconstrainedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// First `NSSplitView` in the view tree, depth first.
@MainActor
func find(in view: NSView) -> NSSplitView? {
    if let split = view as? NSSplitView { return split }
    return view.subviews.lazy.compactMap(find(in:)).first
}

/// Runs the main run loop for `seconds`.
@MainActor
func pump(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
}
