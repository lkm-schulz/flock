import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport

/// Measures the CPU use of the harness process while a settled `ChatView` shows in an offscreen window, and after the
/// window closes. A settled chat only redraws its clocks and progress spinners, so a figure above a few percent points
/// at a layout loop or at work that outlives the view.
@MainActor
enum IdleCheck {
    enum Content: String {
        /// `SampleChat.records`: a transcript taller than most windows.
        case sample
        /// `SubagentShots.records`: a short transcript with running subagents.
        case subagents
        /// The transcript of a running subagent in place of the main conversation.
        case subagent
    }

    private static let offscreen = OffscreenWindows()

    static func run(size: CGSize, seconds: Double, content: Content) {
        let services = SampleChat.services(
            request: nil, theme: .system, records: content == .sample ? nil : SubagentShots.records,
            subagentActivity: content == .sample ? FakeSubagentActivitySource() : SubagentShots.activity
        )
        services.start()
        let selection = content == .subagent ? TranscriptNavigation.Selection(session: SampleChat.agentSession, subagent: "ag-impl") : nil
        weak var closedWindow: NSWindow?
        var open = 0.0
        // The pool releases the closed window and its views; without it they stay alive and keep rendering.
        autoreleasepool {
            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: ChatView(pane: SampleChat.pane, selection: .constant(selection)).environment(services)
                    .frame(width: size.width, height: size.height)
            )
            offscreen.adopt(window)
            window.orderFrontRegardless()
            spin(seconds: 2)
            open = cpuPercent(seconds: seconds)
            window.orderOut(nil)
            window.close()
            closedWindow = window
        }
        spin(seconds: 1)
        let closed = cpuPercent(seconds: seconds)
        print(String(
            format: "%@ %.0fx%.0f: open %.1f%% CPU, closed %.1f%% CPU, window %@", content.rawValue, size.width, size.height,
            open, closed, closedWindow == nil ? "released" : "alive"
        ))
    }

    private static func spin(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
    }

    /// Percentage of one core the process used while the run loop ran for `seconds`.
    private static func cpuPercent(seconds: Double) -> Double {
        let start = cpuSeconds(), wall = Date()
        spin(seconds: seconds)
        return (cpuSeconds() - start) / Date().timeIntervalSince(wall) * 100
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
