import AppKit
import ShellKit
import SwiftUI

/// Keeps every adopted window out of sight of the user and the app inactive, for the probes of `ChatHarness`
/// (`OffscreenPlacement`). Windows keep drawing their real content and stay capturable by window ID.
/// An adopted window sits below the desktop picture and is parked at `OffscreenPlacement.parkingOrigin`; it is parked
/// again whenever it moves or changes screen (state restoration, default placement, display changes).
/// AppKit clamps titled windows so a title bar strip stays on a screen; the window level hides that strip.
@MainActor
public final class OffscreenWindows {
    /// Below the desktop picture window, so no part of an adopted window is visible on any screen.
    static let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)

    private struct Adoption {
        var observers: [NSObjectProtocol]
        var parkedOrigin: CGPoint?
    }

    private var adoptions: [ObjectIdentifier: Adoption] = [:]
    private var parking = false
    private var activationObserver: NSObjectProtocol?

    public init() {
        // `open` without -g, a Dock click or an AppleScript `activate` would take the keyboard from the user.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { NSApp.deactivate() } }
    }

    func adopt(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard adoptions[id] == nil else { return }
        let center = NotificationCenter.default
        let repark: @Sendable (Notification) -> Void = { [weak self, weak window] _ in
            MainActor.assumeIsolated { if let window { self?.park(window) } }
        }
        let names: [Notification.Name] = [
            NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification, NSWindow.didResizeNotification,
        ]
        var observers = names.map { center.addObserver(forName: $0, object: window, queue: .main, using: repark) }
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.release(id) }
        })
        adoptions[id] = Adoption(observers: observers)
        park(window)
    }

    private func release(_ id: ObjectIdentifier) {
        adoptions.removeValue(forKey: id)?.observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func park(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard !parking, adoptions[id] != nil else { return }
        if window.level != Self.level { window.level = Self.level }
        // The origin AppKit clamped the last request to; equal means the window is still parked.
        guard adoptions[id]?.parkedOrigin != window.frame.origin else { return }
        parking = true
        defer { parking = false }
        let screens = NSScreen.screens.map(\.frame)
        let origin = OffscreenPlacement.parkingOrigin(for: window.frame.size, screens: screens)
        window.setFrameOrigin(origin)
        // AppKit clamps the title bar onto a screen when it orders a window in, not on `setFrameOrigin`; a window
        // parked entirely below the screens after a resize has no image for `screencapture`, so one point stays on.
        if !screens.contains(where: { $0.intersects(window.frame) }), let lowest = screens.map(\.minY).min() {
            window.setFrameOrigin(CGPoint(x: origin.x, y: lowest - window.frame.height + 1))
        }
        adoptions[id]?.parkedOrigin = window.frame.origin
    }
}
