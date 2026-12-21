import AgentKit
import AppKit
@testable import HerdrViewUI
import ShellKit

/// Drives the AppKit shell host (`SplitShellController`) in an offscreen window: window resizes that hold columns at
/// their minimum widths, then a replayed divider drag, then resizes again; then a sidebar width restored after the first
/// layout, a replayed sidebar drag and resizes. Prints sidebar width, column widths, split weights and the drags the
/// host reported after each step.
@MainActor
enum ShellProbe {
    private static let offscreen = OffscreenWindows()
    private final class Recorder: ShellHostDelegate {
        var layout: SplitLayout
        let minimums: [Double]
        weak var host: SplitShellController?
        var drags: [String] = []
        var sidebarWidth = 340.0
        var sidebarCollapsed = false

        init(layout: SplitLayout, minimums: [Double]) {
            self.layout = layout
            self.minimums = minimums
        }

        var shellLayout: ShellLayout {
            ShellLayout(sidebarCollapsed: sidebarCollapsed, sidebarWidth: sidebarWidth, columns: zip(layout.splits, minimums).map {
                ShellLayout.Column(id: $0.id, weight: $0.weight, minimum: $1)
            })
        }

        func shellHostToggledSidebar() {}
        func shellHostSidebarChanged(collapsed: Bool) {}
        func shellHostResizedSidebar(width: Double) {
            drags.append("sidebar: \(Int(width))")
            sidebarWidth = width
            host?.apply(shellLayout, animated: false)
        }
        func shellHostDraggedDivider(_ index: Int, leftWidth: Double, rightWidth: Double) {
            drags.append("divider \(index): \(Int(leftWidth)) | \(Int(rightWidth))")
            layout.dragDivider(index, leftWidth: leftWidth, rightWidth: rightWidth)
            host?.apply(shellLayout, animated: false)
        }
        func shellHostLaidOutColumns(width: Double) {}
        func shellHostPlacedColumns(_ frames: [UUID: CGRect]) {}
    }

    static func run() {
        var layout = SplitLayout(pane: nil)
        layout.addSplit(showing: nil)
        layout.addSplit(showing: nil)
        let recorder = Recorder(layout: layout, minimums: [300, 300, 500])
        let shell = SplitShellController(sidebar: plain(), makeColumn: { _ in plain() })
        shell.delegate = recorder
        recorder.host = shell
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1700, height: 600),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = shell
        shell.apply(recorder.shellLayout, animated: false)
        offscreen.adopt(window)
        window.orderFrontRegardless()
        pump()
        report("start, 1700 wide", shell, recorder)
        for width in [1400.0, 1250, 1900, 1700] {
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
            pump()
            report("window \(Int(width)) wide", shell, recorder)
        }
        drag(divider: 0, by: -80, in: shell)
        pump()
        report("divider 0 dragged 80 left", shell, recorder)
        for width in [1300.0, 1700] {
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
            pump()
            report("window \(Int(width)) wide", shell, recorder)
        }
        recorder.sidebarWidth = 300
        shell.apply(recorder.shellLayout, animated: false)
        pump()
        report("sidebar width 300 restored late", shell, recorder)
        drag(sidebarBy: 60, in: shell)
        pump()
        report("sidebar divider dragged 60 right", shell, recorder)
        for width in [1500.0, 1800] {
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
            pump()
            report("window \(Int(width)) wide", shell, recorder)
        }
        window.orderOut(nil)
        window.close()
        collapsedRestore(lateWidth: false)
        collapsedRestore(lateWidth: true)
    }

    /// A window restored with the sidebar collapsed, then expanded: the sidebar opens at the restored width. With
    /// `lateWidth`, the first layout has the default state and the restored state arrives after it, like the scene
    /// storage of the window AppKit creates at launch.
    private static func collapsedRestore(lateWidth: Bool) {
        let recorder = Recorder(layout: SplitLayout(pane: nil), minimums: [300])
        recorder.sidebarWidth = lateWidth ? Double(SplitShellController.sidebarIdeal) : 330
        recorder.sidebarCollapsed = !lateWidth
        let shell = SplitShellController(sidebar: plain(), makeColumn: { _ in plain() })
        shell.delegate = recorder
        recorder.host = shell
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1200, height: 600),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = shell
        shell.apply(recorder.shellLayout, animated: false)
        offscreen.adopt(window)
        window.orderFrontRegardless()
        var frame = window.frame
        frame.size.width = 1200
        window.setFrame(frame, display: true)
        pump()
        let label = lateWidth ? "late" : "early"
        if lateWidth {
            recorder.sidebarWidth = 330
            recorder.sidebarCollapsed = true
            shell.apply(recorder.shellLayout, animated: false)
            pump()
        }
        report("\(label) collapsed restore at 330", shell, recorder)
        recorder.sidebarCollapsed = false
        shell.apply(recorder.shellLayout, animated: true)
        pump(1)
        report("\(label) sidebar expanded", shell, recorder)
        recorder.sidebarCollapsed = true
        shell.apply(recorder.shellLayout, animated: true)
        pump(1)
        recorder.sidebarCollapsed = false
        shell.apply(recorder.shellLayout, animated: true)
        pump(1)
        report("\(label) sidebar collapsed and expanded again", shell, recorder)
        window.orderOut(nil)
        window.close()
    }

    private static func plain() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }

    /// Replays the calls of a divider drag in steps: AppKit asks the split view delegate to constrain each position, then
    /// moves the divider. Synthesized mouse events reach the divider pan gesture of the split view only unreliably in a
    /// window of an inactive app.
    private static func drag(divider index: Int, by delta: CGFloat, in shell: SplitShellController) {
        let split = shell.columnSplitView
        let start = split.arrangedSubviews[index].frame.maxX
        for step in 1 ... 4 {
            let proposed = start + delta * CGFloat(step) / 4
            let position = split.delegate?.splitView?(split, constrainSplitPosition: proposed, ofSubviewAt: index) ?? proposed
            split.setPosition(position, ofDividerAt: index)
            pump(0.05)
        }
    }

    private static func drag(sidebarBy delta: CGFloat, in shell: SplitShellController) {
        let split = shell.splitView
        let start = split.arrangedSubviews[0].frame.maxX
        for step in 1 ... 4 {
            let proposed = start + delta * CGFloat(step) / 4
            let position = shell.splitView(split, constrainSplitPosition: proposed, ofSubviewAt: 0)
            split.setPosition(position, ofDividerAt: 0)
            pump(0.05)
        }
    }

    private static func report(_ step: String, _ shell: SplitShellController, _ recorder: Recorder) {
        let widths = shell.columnSplitView.arrangedSubviews.map { Int($0.frame.width) }
        let weights = recorder.layout.splits.map { String(format: "%.3f", $0.weight) }
        let sidebar = Int(shell.splitView.arrangedSubviews[0].frame.width)
        print("\(step) (\(Int(shell.view.window?.frame.width ?? 0))): sidebar \(sidebar), widths \(widths), weights \(weights), drags \(recorder.drags)")
        recorder.drags = []
    }

    private static func pump(_ seconds: TimeInterval = 0.4) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }
}
