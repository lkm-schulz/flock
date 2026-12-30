import AgentKit
import AppKit
@testable import HerdrViewUI
import HerdrKit
import ShellKit
import SwiftUI

/// Drags each divider between splits of the full window content (`WindowShell` over a `WindowModel`) in an offscreen
/// window, with mouse events the harness hands to the window: the mouse tracking of `NSSplitView` runs as for a real
/// drag, and the pointer stays where it is. Prints, after each resize of the columns, the frame of the shell content in
/// the window, the sidebar width and the column widths. Sidebar expanded and collapsed to the dock, two and three splits,
/// large-display and laptop window widths.
/// Fails (exit status 1) when the shell content leaves the window bounds, when the sidebar or a column beside neither
/// side of the dragged divider changes its width by more than one pixel at any step, or when a drag does not move its
/// divider.
@MainActor
enum SplitDragProbe {
    private static let offscreen = OffscreenWindows()

    static func run() -> Bool {
        var passed = true
        for sidebar in [SidebarMode.expanded, .dock] {
            for splits in [2, 3] {
                // Large display: every column has room both ways. Laptop: columns at or near their minimums.
                for width in [splits == 2 ? 1700.0 : 2000, 1512] {
                    for divider in 0 ..< splits - 1 {
                        passed = run(splits: splits, divider: divider, sidebar: sidebar, width: width) && passed
                    }
                }
            }
        }
        print(passed ? "PASS: shell filled the window, other columns kept their widths, dividers moved"
            : "FAIL: see the lines marked <--")
        return passed
    }

    private static func run(splits: Int, divider: Int, sidebar: SidebarMode, width: Double) -> Bool {
        autoreleasepool {
            let services = SampleChat.services(request: nil, theme: .system)
            services.start()
            let model = WindowModel(services: services)
            var layout = SplitLayout(pane: SampleChat.pane)
            for _ in 1 ..< splits { layout.addSplit(showing: SampleChat.pane) }
            model.layout = layout
            model.restoreSidebar(sidebar)
            model.isRestored = true
            let window = UnconstrainedWindow(
                contentRect: CGRect(x: 0, y: 0, width: width, height: 700),
                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: WindowShell(model: model).environment(services))
            // As the app window (`windowResizability(.contentMinSize)`): the content sets the window minimum, not its size.
            host.sizingOptions = [.minSize]
            window.contentView = host
            offscreen.adopt(window)
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            pump(1.5)
            guard let content = window.contentView, let outer = find(in: content), let columns = outer.arrangedSubviews
                .last.flatMap(find(in:))
            else {
                print("no split views")
                return false
            }
            let label = "\(Int(width)) wide, \(splits) splits, divider \(divider), sidebar \(sidebar)"
            let minimums = (columns.delegate as? NSSplitViewController)?.splitViewItems.map(\.minimumThickness) ?? []
            let reporter = Reporter(label: label, content: content, outer: outer, columns: columns, minimums: minimums)
            print("\(label): window content minimum \(window.contentMinSize)")
            reporter.report("start")
            NotificationCenter.default.addObserver(
                reporter, selector: #selector(Reporter.resized), name: NSSplitView.didResizeSubviewsNotification, object: columns
            )
            defer { NotificationCenter.default.removeObserver(reporter) }
            for delta in splits == 2 ? [-120.0, 160] : [-60, 80] {
                reporter.begin(divider: divider)
                drag(divider: divider, of: columns, by: delta, in: window)
                pump(0.5)
                reporter.report("after drag by \(Int(delta))")
                reporter.end(expected: delta)
            }
            return reporter.passed
        }
    }

    /// Prints the shell frame and widths; `passed` turns false at the first step where the shell leaves the window or the
    /// sidebar or a column away from the dragged divider changes its width, and when a drag leaves its divider in place
    /// although the column it shrinks was wider than its minimum.
    @MainActor private final class Reporter: NSObject {
        let label: String
        let content: NSView, outer: NSSplitView, columns: NSSplitView
        let minimums: [CGFloat]
        var passed = true
        private var divider: Int?
        private var before: [CGFloat] = []
        private var sidebarBefore: CGFloat = 0

        init(label: String, content: NSView, outer: NSSplitView, columns: NSSplitView, minimums: [CGFloat]) {
            self.label = label
            self.minimums = minimums
            self.content = content
            self.outer = outer
            self.columns = columns
        }

        @objc func resized(_ note: Notification) { report("resize") }

        func begin(divider: Int) {
            self.divider = divider
            before = widths
            sidebarBefore = outer.arrangedSubviews[0].frame.width
        }

        func end(expected delta: Double) {
            guard let divider else { return }
            let moved = widths[divider] - before[divider]
            // A drag moves the divider by the pointer distance, or less where a column reaches its minimum; a drag
            // toward a column already at its minimum leaves the divider in place.
            let shrinking = delta < 0 ? divider : divider + 1
            let room = minimums.indices.contains(shrinking) ? before[shrinking] - minimums[shrinking] : .infinity
            if room < 0.5 {
                print("\(label): divider \(divider) moved \(fmt(moved)) for a drag by \(Int(delta)), column \(shrinking) at its minimum")
            } else if abs(moved) < 0.5 || (moved < 0) != (delta < 0) {
                passed = false
                print("\(label): divider \(divider) moved \(fmt(moved)) for a drag by \(Int(delta))  <-- drag")
            }
            self.divider = nil
        }

        private var widths: [CGFloat] { columns.arrangedSubviews.map(\.frame.width) }

        func report(_ step: String) {
            let frame = outer.convert(outer.bounds, to: nil)
            let fills = abs(frame.minX) < 0.5 && abs(frame.width - content.bounds.width) < 0.5
            let current = widths
            // At mouse down, before it asks the delegate for a position, `NSSplitView` pins the dragged divider at its
            // frame, rounded to pixels; a column after it can then take its share rounded the other way, by one pixel,
            // until the first position of the drag. Wider changes fail; that one pixel is marked only.
            let pixel = 1 / (content.window?.backingScaleFactor ?? 1)
            var moved: [Int] = [], nudged: [Int] = []
            if let divider, current.count == before.count {
                let others = current.indices.filter { $0 != divider && $0 != divider + 1 && abs(current[$0] - before[$0]) >= 0.25 }
                moved = others.filter { abs(current[$0] - before[$0]) > pixel + 0.01 }
                nudged = others.filter { !moved.contains($0) }
            }
            let sidebar = outer.arrangedSubviews[0]
            let sidebarMoved = divider != nil && abs(sidebar.frame.width - sidebarBefore) >= 0.25
            passed = passed && fills && moved.isEmpty && !sidebarMoved
            var marks = fills ? "" : "  <-- off"
            if !moved.isEmpty { marks += "  <-- column \(moved.map(String.init).joined(separator: ", ")) changed" }
            if !nudged.isEmpty { marks += "  (column \(nudged.map(String.init).joined(separator: ", ")) off by one pixel)" }
            if sidebarMoved { marks += "  <-- sidebar changed" }
            print("\(label), \(step): shell x \(fmt(frame.minX)) width \(fmt(frame.width)) of \(fmt(content.bounds.width)), sidebar \(fmt(sidebar.frame.width)), columns \(current.map(fmt))\(marks)")
        }
    }

    /// Hands mouse down, drags and mouse up at the divider to the window, one event per run loop turn as from a mouse.
    /// The window server never sees these events, so the pointer stays; the pan gesture recognizer of the split view
    /// tracks the drag from the events the window receives.
    private static func drag(divider index: Int, of split: NSSplitView, by delta: CGFloat, in window: NSWindow) {
        let left = split.arrangedSubviews[index].frame
        let start = split.convert(CGPoint(x: left.maxX + split.dividerThickness / 2, y: split.bounds.midY), to: nil)
        let steps = 24
        func event(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: start.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            )!
        }
        window.sendEvent(event(.leftMouseDown, x: start.x))
        pump(0.05)
        for step in 1 ... steps {
            window.sendEvent(event(.leftMouseDragged, x: start.x + delta * CGFloat(step) / CGFloat(steps)))
            pump(0.017)
        }
        window.sendEvent(event(.leftMouseUp, x: start.x + delta))
        pump(0.3)
    }

    nonisolated private static func fmt(_ value: CGFloat) -> String { String(format: "%.1f", value) }
}
