import AgentKit
import AppKit
@testable import HerdrViewUI
import PerfKit
import Synchronization
import SwiftUI

/// Drags the sidebar divider of a full window (`RootView`) in an offscreen window, with mouse events the harness hands to
/// the window as `SplitDragProbe` does, and counts the view body evaluations (`Perf.event` in category `.views`) per drag
/// step and after the drag rests. Laptop and large-display window widths.
/// Fails (exit status 1) when `WindowContent.body` evaluates during the drag steps (it must not read the sidebar width)
/// when the sidebar width does not change over the drag, or when the window has no split view.
@MainActor
enum SidebarDragProbe {
    private static let offscreen = OffscreenWindows()
    private static let steps = 24

    static func run() -> Bool {
        let counter = Counter()
        Perf.install(counter)
        var passed = true
        for width in [1512.0, 2000] { passed = run(width: width, counter: counter) && passed }
        print(passed ? "PASS: sidebar moved, WindowContent.body did not run during the drag steps"
            : "FAIL: see the lines marked <--")
        return passed
    }

    private static func run(width: Double, counter: Counter) -> Bool {
        autoreleasepool {
            let services = SampleChat.services(request: nil, theme: .system)
            let window = UnconstrainedWindow(
                contentRect: CGRect(x: 0, y: 0, width: width, height: 800),
                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RootView().environment(services))
            host.sizingOptions = [.minSize]
            window.contentView = host
            offscreen.adopt(window)
            window.orderFrontRegardless()
            defer { window.orderOut(nil); window.close() }
            pump(2)
            guard let split = find(in: host) else {
                print("\(Int(width)) wide: no split view  <-- fail")
                return false
            }
            let before = split.arrangedSubviews[0].frame.width
            let start = split.convert(CGPoint(x: before + split.dividerThickness / 2, y: split.bounds.midY), to: nil)
            func event(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: start.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                )!
            }
            window.sendEvent(event(.leftMouseDown, x: start.x))
            pump(0.05)
            counter.reset()
            let delta: CGFloat = 96
            for step in 1 ... steps {
                window.sendEvent(event(.leftMouseDragged, x: start.x + delta * CGFloat(step) / CGFloat(steps)))
                pump(0.017)
            }
            let drag = counter.take()
            window.sendEvent(event(.leftMouseUp, x: start.x + delta))
            pump(0.6)
            let rest = counter.take()
            let after = split.arrangedSubviews[0].frame.width
            print("\(Int(width)) wide: sidebar \(Int(before)) -> \(Int(after)) in \(steps) steps")
            let bodies = drag["WindowContent.body", default: 0]
            print("  per step: \(format(drag, per: Double(steps)))\(bodies == 0 ? "" : "  <-- WindowContent.body ran \(bodies) times")")
            print("  after release (rest 600 ms): \(format(rest, per: 1))")
            let moved = abs(after - before) >= 0.5
            if !moved { print("  sidebar did not move  <-- dead drag") }
            return bodies == 0 && moved
        }
    }

    private static func format(_ counts: [String: Int], per divisor: Double) -> String {
        guard !counts.isEmpty else { return "none" }
        return counts.sorted { $0.key < $1.key }
            .map { "\($0.key) \(String(format: "%.2f", Double($0.value) / divisor))" }
            .joined(separator: ", ")
    }

    /// Counts `.views` events by name.
    private final class Counter: PerfRecorder {
        private let counts = Mutex<[String: Int]>([:])

        func begin(_ name: StaticString, _ category: PerfCategory) -> PerfInterval {
            PerfInterval(name: name, category: category, start: 0, token: 0)
        }

        func end(_ interval: PerfInterval, units: Int) {}
        func event(_ name: StaticString, _ category: PerfCategory, units: Int) {
            guard category == .views else { return }
            counts.withLock { $0["\(name)", default: 0] += 1 }
        }

        func hang(start: UInt64, end: UInt64) {}
        func flush() {}
        func reset() { counts.withLock { $0 = [:] } }
        func take() -> [String: Int] { counts.withLock { counts in defer { counts = [:] }; return counts } }
    }
}
