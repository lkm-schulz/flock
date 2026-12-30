import AgentKit
import AppKit
@testable import HerdrViewUI
import ShellKit
import SwiftUI

/// Shows the window of `dock-shots` (a chat split, a terminal split, a read-only copy of the chat) in an offscreen
/// window at the minimum window width and at laptop width, sidebar docked and expanded, and prints for each transcript
/// the distance between the visible end and the end of the content after the first show settles.
/// Fails (exit status 1) when a transcript does not overflow its scroll view, or rests above its end by more than
/// `ScrollEdge.endTolerance` (`ScrollEdge.isAtEnd`): the bottom tolerance of `ScrollEdge.isAtBottom` (24 pt) hid the
/// last line under the bottom bar.
@MainActor
enum FirstScrollProbe {
    static func run() -> Bool {
        var passed = true
        for sidebar in [SidebarMode.dock, .expanded] {
            for minimum in [true, false] {
                passed = run(sidebar: sidebar, minimum: minimum) && passed
            }
        }
        print(passed ? "PASS: every transcript showed its end" : "FAIL: see the lines marked <--")
        return passed
    }

    private static func run(sidebar: SidebarMode, minimum: Bool) -> Bool {
        autoreleasepool {
            var edges: [String: ScrollEdge] = [:]
            let observer = TranscriptScrollObserver { pane, readOnly, edge in
                edges["\(pane.rawValue)\(readOnly ? " read-only" : "")"] = edge
            }
            let (view, model) = DockShots.window(splits: 3, dark: false, sidebar: sidebar)
            let width = minimum ? WindowShell.minimumWidth(of: model).rounded(.up) : 1512
            // As `Snapshot.write` shows the window of `dock-shots`.
            let (window, host) = Snapshot.open(
                view.environment(\.transcriptScrollObserver, observer), size: CGSize(width: width, height: 900), dark: false
            )
            defer { window.orderOut(nil); window.close() }
            Snapshot.pump(host, for: .milliseconds(1500))
            var passed = true
            for (key, edge) in edges.sorted(by: { $0.key < $1.key }) {
                // A transcript that fits rests at its end trivially and checks nothing.
                let problem = edge.fits ? " <-- did not overflow" : edge.isAtEnd ? "" : " <--"
                passed = passed && problem.isEmpty
                print(String(
                    format: "%@ %@ width %.0f %@: content %.0f, container %.0f, insets %.0f/%.0f, distance to end %.1f%@",
                    "\(sidebar)", minimum ? "minimum" : "laptop", width, key, edge.contentHeight, edge.containerHeight,
                    edge.insetTop, edge.insetBottom, edge.distanceToBottom, problem
                ))
            }
            if edges.count != 2 {
                print("\(sidebar) \(minimum ? "minimum" : "laptop"): \(edges.count) transcripts <--")
                passed = false
            }
            return passed
        }
    }

}
