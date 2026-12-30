import AppKit
@testable import HerdrViewUI
import ShellKit
import SwiftUI

/// Steps through the command palette by key and by hover and checks that exactly one row is highlighted after each step;
/// then checks that the search field holds the keyboard after a command opened the bar again.
@MainActor
enum PaletteHighlightProbe {
    static func run(directory: URL) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        setvbuf(stdout, nil, _IOLBF, 0)
        var failures = 0, checks = 0
        for (interval, recent) in [(20, []), (20, ["new_workspace", "new_tab"]), (150, ["new_workspace", "new_tab"])] {
            UserDefaults.standard.register(defaults: [PreferenceKey.recentCommands: recent])
            let (view, model) = CommandBarShots.window(dark: true)
            let (window, host) = Snapshot.open(view, size: CGSize(width: 1100, height: 700), dark: true)
            Snapshot.pump(host, for: .milliseconds(600))
            model.perform(.commandPalette)
            // The list unfolds after the field; wait for its first highlight.
            for _ in 0 ..< 40 where highlights(host).0 != 1 { Snapshot.pump(host, for: .milliseconds(250)) }
            func check(_ step: String) {
                Snapshot.pump(host, for: .milliseconds(interval))
                // Let a legitimate fade finish; a highlight still there afterwards is stuck.
                Snapshot.pump(host, for: .milliseconds(200))
                let (count, image) = highlights(host)
                checks += 1
                guard count != 1 else { return }
                failures += 1
                print("\(interval) ms, \(recent.count) recent, \(step): \(count) highlighted rows")
                try? image?.representation(using: .png, properties: [:])?
                    .write(to: directory.appending(path: "\(interval)-\(recent.count)-\(step).png"))
            }
            for query in ["", "n", "ne", "new", "new "] {
                if !query.isEmpty { model.setCommandBarQuery(query) }
                check("query-\(query.count)")
                for index in 0 ..< 3 {
                    _ = model.commandBarKey(.down)
                    check("query-\(query.count)-down-\(index)")
                }
                _ = model.commandBarKey(.up)
                check("query-\(query.count)-up")
                for (index, item) in (model.commandBar?.items(in: model.commandBarContext) ?? []).prefix(4).enumerated() {
                    model.selectCommandBarItem(item)
                    check("query-\(query.count)-hover-\(index)")
                }
            }
            // Past the visible rows: a selection the list does not scroll to shows no highlight.
            model.setCommandBarQuery("")
            for index in 0 ..< 24 {
                _ = model.commandBarKey(.down)
                if index % 6 == 5 { check("scrolled-\(index)") }
            }
            print("\(interval) ms, \(recent.count) recent: done, \(checks) checks, \(failures) failures so far")
            window.orderOut(nil)
            window.close()
        }
        for command in ["new_split", "switch_pane"] {
            let (view, model) = CommandBarShots.window(dark: true)
            let (window, host) = Snapshot.open(view, size: CGSize(width: 1800, height: 700), dark: true)
            Snapshot.pump(host, for: .milliseconds(600))
            model.window = window
            model.perform(.commandPalette)
            Snapshot.pump(host, for: .milliseconds(1500))
            let first = window.firstResponder is NSText
            if let row = model.paletteCommands.first(where: { $0.row.id == command })?.row {
                model.pickCommandBarItem(.command(row), inNewSplit: false)
            }
            Snapshot.pump(host, for: .milliseconds(1500))
            let again = window.firstResponder is NSText && model.commandBar?.mode == .quickOpen
            print("keyboard in field: opened \(first), reopened by \(command) \(again)")
            checks += 1
            if !first || !again { failures += 1 }
            window.orderOut(nil)
            window.close()
        }
        print("\(checks) checks, \(failures) failures")
        return failures == 0
    }

    /// Rows with a highlight at least 20 pt high, in the column with the most of them; the panel position depends on the
    /// layout. Reads the bitmap directly: `colorAt` takes seconds per image.
    private static func highlights(_ host: NSView) -> (Int, NSBitmapImageRep?) {
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return (-1, nil) }
        host.cacheDisplay(in: host.bounds, to: image)
        guard let data = image.bitmapData else { return (-1, image) }
        let scale = image.pixelsHigh / Int(host.bounds.height), pixel = image.bitsPerPixel / 8
        var best = 0
        for x in stride(from: 300 * scale, to: 900 * scale, by: 8 * scale) {
            var runs = 0, length = 0
            for y in 0 ... image.pixelsHigh {
                let color = data + min(y, image.pixelsHigh - 1) * image.bytesPerRow + x * pixel
                if y < image.pixelsHigh, Int(color[2]) > Int(color[0]) + 20 {
                    length += 1
                } else {
                    if length >= 20 * scale { runs += 1 }
                    length = 0
                }
            }
            best = max(best, runs)
        }
        return (best, image)
    }
}
