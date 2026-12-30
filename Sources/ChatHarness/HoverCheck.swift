import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import SwiftUI

/// Hovers a link in a `ChatView` through mouse-moved events and checks the window server image for the underline,
/// light and dark. Exits with status 1 when the underline does not appear on hover, stays after leaving the link, or
/// the cursor is not the pointing hand over the link and the I-beam off it.
///
/// Nothing calls `setHoveredLink` or forces a full redraw: the run loop draws only views that the events marked as
/// needing display, as the display cycle of the app does.
/// Synthetic events reach no tracking area through `NSWindow.sendEvent` in the offscreen inactive harness
/// (docs/design-rationale.md), so `deliver` routes each event to the owners of the mouse-moved tracking areas under it, as
/// AppKit does for the areas the window server reports the pointer inside.
@MainActor
enum HoverCheck {
    private static let offscreen = OffscreenWindows()
    private static let size = CGSize(width: 700, height: 420)

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var failures: [String] = []
        for dark in [false, true] {
            autoreleasepool { failures += check(dark: dark, directory: directory) }
        }
        if failures.isEmpty {
            print("hover: pass")
        } else {
            failures.forEach { print("hover: FAIL \($0)") }
            exit(1)
        }
    }

    private static func check(dark: Bool, directory: URL) -> [String] {
        let name = dark ? "dark" : "light"
        let records: [TranscriptRecord] = [
            .entry(TranscriptEntry(id: "u1", content: .userPrompt(UserPrompt(text: "Where is the spec?")))),
            .entry(TranscriptEntry(id: "a1", content: .assistantText(
                "```swift\nlet value = 1\n```\n\nSee [the CommonMark spec](https://spec.commonmark.org) for the rules on link text."
            ))),
        ]
        let services = SampleChat.services(request: nil, theme: .system, records: records)
        services.start()
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(
            rootView: ChatView(pane: SampleChat.pane, selection: .constant(nil)).environment(services)
                .frame(width: size.width, height: size.height)
        )
        offscreen.adopt(window)
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.close()
        }
        settle(window, seconds: 1.5)
        guard let host = window.contentView, let (view, link) = linkView(in: host), let segment = view.firstSegment(link) else {
            return ["\(name): no link in the chat"]
        }
        let linkRect = view.convert(segment, to: nil)
        let onLink = CGPoint(x: linkRect.midX, y: linkRect.midY)
        // Past the link on the same line, still inside the text view.
        let offLink = CGPoint(x: linkRect.maxX + 40, y: linkRect.midY)

        let rest = capture(window, to: directory.appending(path: "hover-\(name)-rest.png"))
        NSCursor.arrow.set()
        deliver(mouseMoved(at: onLink, in: window), in: host)
        let cursorOnLink = NSCursor.current == NSCursor.pointingHand
        let target = view.toolTip
        settle(window, seconds: 0.3)
        let hovered = capture(window, to: directory.appending(path: "hover-\(name)-hovered.png"))
        deliver(mouseMoved(at: offLink, in: window), in: host)
        let cursorOffLink = NSCursor.current == NSCursor.iBeam
        settle(window, seconds: 0.3)
        let left = capture(window, to: directory.appending(path: "hover-\(name)-left.png"))

        // The underline sits below the baseline inside the line; a little margin keeps antialiasing in the region.
        let region = linkRect.insetBy(dx: -2, dy: -3)
        var failures: [String] = []
        if let rest, let hovered, let left {
            let shown = changedPixels(rest, hovered, in: region, window: window)
            let removed = changedPixels(rest, left, in: region, window: window)
            print("hover \(name): \(shown) pixels changed on hover, \(removed) after leaving the link")
            // The underline spans the link width in pixels; a few pixels are antialiasing noise.
            if shown < Int(linkRect.width) { failures.append("\(name): no underline on hover (\(shown) pixels changed)") }
            if removed > 4 { failures.append("\(name): underline stays after leaving the link (\(removed) pixels changed)") }
        } else {
            failures.append("\(name): screencapture wrote no image")
        }
        if target != "https://spec.commonmark.org" { failures.append("\(name): incorrect link tooltip") }
        if view.toolTip != nil { failures.append("\(name): tooltip stays after leaving the link") }
        if !cursorOnLink { failures.append("\(name): no pointing hand over the link") }
        if !cursorUpdate(at: onLink, in: view, expect: .pointingHand) {
            failures.append("\(name): cursorUpdate over the link sets no pointing hand")
        }
        if !cursorUpdate(at: offLink, in: view, expect: .iBeam) {
            failures.append("\(name): cursorUpdate over text sets no I-beam")
        }
        if !cursorOffLink { failures.append("\(name): no I-beam after leaving the link") }
        return failures
    }

    private static func mouseMoved(at point: CGPoint, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        )!
    }

    /// Sends a cursor-update event at `point` (window coordinates) to `view` and reports whether `expected` is then set.
    private static func cursorUpdate(at point: CGPoint, in view: NSView, expect expected: NSCursor) -> Bool {
        NSCursor.arrow.set()
        guard let event = NSEvent.enterExitEvent(
            with: .cursorUpdate, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ) else { return false }
        view.cursorUpdate(with: event)
        return NSCursor.current == expected
    }

    /// Sends `event` to the owners of the mouse-moved tracking areas of `view` and its descendants that contain it.
    private static func deliver(_ event: NSEvent, in view: NSView) {
        let point = view.convert(event.locationInWindow, from: nil)
        for area in view.trackingAreas where area.options.contains(.mouseMoved) {
            let rect = area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect
            if rect.contains(point), let owner = area.owner as? NSResponder { owner.mouseMoved(with: event) }
        }
        view.subviews.forEach { deliver(event, in: $0) }
    }

    private static func linkView(in view: NSView) -> (MarkdownNSTextView, NSRange)? {
        if let text = view as? MarkdownNSTextView, let storage = text.textStorage {
            var link: NSRange?
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                if value != nil { link = range; stop.pointee = true }
            }
            if let link { return (text, link) }
        }
        for subview in view.subviews { if let found = linkView(in: subview) { return found } }
        return nil
    }

    /// Runs the run loop and draws the views marked as needing display, as the display cycle of a running app does.
    private static func settle(_ window: NSWindow, seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            window.displayIfNeeded()
        }
    }

    /// Window server image of `window`, also written to `url`.
    private static func capture(_ window: NSWindow, to url: URL) -> NSBitmapImageRep? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            print("screencapture failed: \(error.localizedDescription)")
            return nil
        }
        print(url.path)
        return (try? Data(contentsOf: url)).flatMap(NSBitmapImageRep.init(data:))
    }

    /// Pixels inside `region` (window coordinates) whose color differs between the two window images.
    private static func changedPixels(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in region: CGRect, window: NSWindow) -> Int {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return Int.max }
        // The image covers the window frame; window coordinates start at its bottom left.
        let scale = CGFloat(a.pixelsHigh) / window.frame.height
        let minX = max(0, Int(region.minX * scale)), maxX = min(a.pixelsWide, Int(region.maxX * scale))
        let minY = max(0, Int((window.frame.height - region.maxY) * scale))
        let maxY = min(a.pixelsHigh, Int((window.frame.height - region.minY) * scale))
        var changed = 0
        for y in minY ..< maxY {
            for x in minX ..< maxX {
                guard let one = a.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      let two = b.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let delta = max(
                    abs(one.redComponent - two.redComponent), abs(one.greenComponent - two.greenComponent),
                    abs(one.blueComponent - two.blueComponent)
                )
                if delta > 0.15 { changed += 1 }
            }
        }
        return changed
    }
}

extension MarkdownNSTextView {
    /// Frame of the first line of `range`, in view coordinates.
    fileprivate func firstSegment(_ range: NSRange) -> CGRect? {
        guard let layoutManager = textLayoutManager, let content = layoutManager.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return nil }
        var result: CGRect?
        layoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
            result = frame
            return false
        }
        return result?.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }
}
