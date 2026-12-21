// Lists the windows of running dev-channel HerdrView builds (bundle id prefix dev.herdrview.HerdrView.dev), one per line,
// tab-separated: window id, bundle id, window layer, bounds x,y,w,h (global top-left coordinates), visible screen area
// in square points (window bounds clipped to the screens, 0 when below the desktop picture), title.
// Release builds are never listed. Titles need the Screen Recording permission of the calling terminal.
// Usage: swift scripts/dev-windows.swift
import AppKit

let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))
// NSScreen frames use bottom-left coordinates; CGWindow bounds use top-left coordinates of the primary screen.
let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
let screens = NSScreen.screens.map { frame in
    CGRect(x: frame.frame.minX, y: primaryHeight - frame.frame.maxY, width: frame.frame.width, height: frame.frame.height)
}
let infos = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
for info in infos {
    guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
          let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
          bundle.hasPrefix("dev.herdrview.HerdrView.dev"),
          let id = info[kCGWindowNumber as String] as? Int,
          let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
          let bounds = CGRect(dictionaryRepresentation: boundsInfo)
    else { continue }
    let layer = info[kCGWindowLayer as String] as? Int ?? 0
    let onScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? false
    let area = !onScreen || layer < desktopLevel ? 0 : screens.reduce(0.0) { sum, screen in
        let overlap = screen.intersection(bounds)
        return sum + (overlap.isNull ? 0 : overlap.width * overlap.height)
    }
    let title = info[kCGWindowName as String] as? String ?? ""
    let rect = "\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width)),\(Int(bounds.height))"
    print([String(id), bundle, String(layer), rect, String(Int(area)), title].joined(separator: "\t"))
}
