import AgentKit
import AppKit
@testable import HerdrViewUI
import SwiftUI

/// Renders SwiftUI views offscreen into PNG files.
@MainActor
enum Snapshot {
    private static let offscreen = OffscreenWindows()

    /// Lays `view` out in an offscreen window of `size` with `appearance`, lets asynchronous work run for `settle`,
    /// and writes the window content to `url` with `screencapture` (needs the Screen Recording permission).
    /// `prepare` runs on the hosting view after `settle`, followed by another `settle`, for example to scroll.
    static func write<V: View>(
        _ view: V, size: CGSize, dark: Bool, to url: URL, settle: Duration = .milliseconds(600),
        prepare: ((NSView) -> Void)? = nil
    ) {
        // The harness runs outside `NSApplication.run`, so nothing drains the pool around a shot; without this pool
        // every closed window and its views stay alive and keep rendering.
        autoreleasepool { render(view, size: size, dark: dark, to: url, settle: settle, prepare: prepare) }
    }

    /// Lays `view` out like `write`, runs `action` after `settle`, then captures `frames` window images `interval`
    /// apart into `<base>-<index>.png`; for animations. Captures start without waiting for each other, so each image
    /// shows the window at most one capture duration after its scheduled time.
    static func writeFrames<V: View>(
        _ view: V, size: CGSize, dark: Bool, base: URL, settle: Duration = .milliseconds(800),
        frames: Int, interval: Duration, action: @escaping () -> Void
    ) -> [URL] {
        autoreleasepool {
            let (window, host) = open(view, size: size, dark: dark)
            pump(host, for: settle)
            action()
            var captures: [(URL, Process)] = []
            for index in 0 ..< frames {
                let url = base.deletingLastPathComponent()
                    .appending(path: "\(base.lastPathComponent)-\(String(format: "%02d", index)).png")
                captures.append((url, capture(window, to: url)))
                pump(host, for: interval)
            }
            captures.forEach { $0.1.waitUntilExit() }
            window.orderOut(nil)
            window.close()
            return captures.map(\.0)
        }
    }

    static func open<V: View>(_ view: V, size: CGSize, dark: Bool) -> (NSWindow, NSView) {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = host
        // AppKit keeps titled windows on a screen; the app parking keeps the window hidden yet capturable.
        offscreen.adopt(window)
        window.orderFrontRegardless()
        return (window, host)
    }

    static func pump(_ host: NSView, for duration: Duration) {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
            // Views inserted after the first frame (a transcript that loaded) start their tasks on display.
            host.displayIfNeeded()
        }
    }

    /// Starts `screencapture` of `window` into `url`.
    /// Rendering the layer tree or `cacheDisplay` drops Liquid Glass content; the window server image keeps it.
    /// The parked window is below every screen and the desktop picture, so the capture needs no visible window.
    static func capture(_ window: NSWindow, to url: URL) -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        do {
            try process.run()
        } catch {
            print("screencapture failed: \(error.localizedDescription)")
        }
        return process
    }

    private static func render<V: View>(
        _ view: V, size: CGSize, dark: Bool, to url: URL, settle: Duration, prepare: ((NSView) -> Void)?
    ) {
        let (window, host) = open(view, size: size, dark: dark)
        pump(host, for: settle)
        if let prepare {
            prepare(host)
            pump(host, for: settle)
        }
        host.displayIfNeeded()
        let process = capture(window, to: url)
        if process.isRunning { process.waitUntilExit() }
        window.orderOut(nil)
        window.close()
    }
}
