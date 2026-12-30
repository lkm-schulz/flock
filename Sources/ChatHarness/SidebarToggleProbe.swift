import AgentKit
import AppKit
@testable import HerdrViewUI

/// Collapses the sidebar of the AppKit shell host (`SplitShellController`) with animation in an offscreen window and
/// expands it again after a delay, from within the collapse animation to after its end, then once more at another
/// sidebar width.
/// Fails (exit status 1) when the split view and the sidebar item disagree on the collapse state once the animations
/// end (`NSSplitView.isSubviewCollapsed` against `NSSplitViewItem.isCollapsed`), or when the expanded sidebar misses
/// the layout width. In that state the proactive hover peek of AppKit asserts ("Cannot peek a view that is
/// uncollapsed") and leaves the split view without its sidebar (docs/design-rationale.md#sidebar-hover-peek-assertion).
@MainActor
enum SidebarToggleProbe {
    private static let offscreen = OffscreenWindows()

    private final class Recorder: ShellHostDelegate {
        func shellHostToggledSidebar() {}
        func shellHostSidebarChanged(collapsed: Bool) {}
        func shellHostResizedSidebar(width: Double) {}
        func shellHostDraggedDivider(_ index: Int, leftWidth: Double, rightWidth: Double) {}
        func shellHostLaidOutColumns(width: Double) {}
        func shellHostPlacedColumns(_ frames: [UUID: CGRect]) {}
    }

    static func run() -> Bool {
        var passed = true
        for delay in [0.02, 0.05, 0.1, 0.15, 0.25, 1.0] {
            passed = run(expandAfter: delay, expandedWidth: 300) && passed
        }
        passed = run(expandAfter: 1.0, expandedWidth: 360) && passed
        print(passed ? "PASS: split view and sidebar item agree after every toggle" : "FAIL: see the lines marked <--")
        return passed
    }

    private static func run(expandAfter delay: TimeInterval, expandedWidth: Double) -> Bool {
        autoreleasepool {
            let recorder = Recorder()
            let shell = SplitShellController(sidebar: plain(), makeColumn: { _ in plain() })
            shell.delegate = recorder
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1400, height: 700),
                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = shell
            let column = ShellLayout.Column(id: UUID(), weight: 1, minimum: 320)
            func layout(collapsed: Bool, width: Double) -> ShellLayout {
                ShellLayout(sidebarCollapsed: collapsed, sidebarWidth: width, columns: [column])
            }
            shell.apply(layout(collapsed: false, width: 300), animated: false)
            offscreen.adopt(window)
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            pump(0.5)
            shell.apply(layout(collapsed: true, width: 300), animated: true)
            pump(delay)
            shell.apply(layout(collapsed: false, width: expandedWidth), animated: true)
            pump(1)
            let split = shell.splitView
            let sidebar = split.arrangedSubviews[0]
            let itemCollapsed = shell.splitViewItems[0].isCollapsed
            let viewCollapsed = split.isSubviewCollapsed(sidebar)
            let width = sidebar.frame.width
            let agrees = !itemCollapsed && !viewCollapsed && abs(width - expandedWidth) < 0.5
            let label = "expand \(Int(delay * 1000)) ms after collapse, width \(Int(expandedWidth))"
            print("\(label): item collapsed \(itemCollapsed), view collapsed \(viewCollapsed), width \(Int(width))"
                + (agrees ? "" : "  <-- fail"))
            return agrees
        }
    }

    private static func plain() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }
}
