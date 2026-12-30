import ActivityUI
import AppKit
import FlockKit

@MainActor
final class ServiceMenu: NSObject, NSMenuDelegate {
    private let engine: SessionEngine
    private let app: URL
    private var appName: String { app.deletingPathExtension().lastPathComponent }
    private let preferences = MenuActivity.preferences
    private var item: NSStatusItem?
    private var activity = MenuActivity(Catalog())
    private var stopping = false

    init(engine: SessionEngine, app: URL) {
        self.engine = engine
        self.app = app
        super.init()
        preferences.addObserver(self, forKeyPath: MenuActivity.visibilityKey, options: [.initial, .new], context: nil)
        Task { [weak self] in
            for await _ in await engine.activityChanges {
                guard let self else { return }
                let current = await engine.menuActivity
                guard current != activity else { continue }
                activity = current
                updateButton()
            }
        }
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                            change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        Task { @MainActor in self.updateVisibility() }
    }

    private func updateVisibility() {
        let visible = preferences.object(forKey: MenuActivity.visibilityKey) as? Bool ?? true
        if visible, item == nil {
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item?.menu = menu
            updateButton()
        } else if !visible, let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
        }
    }

    private var summary: String {
        if activity.error != nil { return "Session data unavailable" }
        var counts: [String] = []
        if !activity.working.isEmpty { counts.append("\(activity.working.count) working") }
        if !activity.waiting.isEmpty { counts.append("\(activity.waiting.count) waiting") }
        if !activity.done.isEmpty { counts.append("\(activity.done.count) done") }
        return counts.isEmpty ? "Idle" : counts.joined(separator: ", ")
    }

    private func updateButton() {
        guard let button = item?.button else { return }
        button.image = MenuBird.image(activity.indicator)
        button.toolTip = "\(appName): " + summary
        button.setAccessibilityLabel("\(appName): " + summary)
    }

    private var runningApp: NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.executableURL == executable }
    }

    private var executable: URL { app.appending(path: "Contents/MacOS/Flock") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult func add(_ name: String, _ action: Selector?, link: URL? = nil) -> NSMenuItem {
            let row = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
            row.target = self
            row.representedObject = link
            row.isEnabled = action != nil && !stopping
            return row
        }
        add(stopping ? "Stopping \(appName)…" : "\(appName) · " + summary, nil)
        if let error = activity.error { add(error, nil) }
        func singleLine(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        func truncated(_ text: String) -> String {
            text.count > 60 ? String(text.prefix(59)) + "…" : text
        }
        let display = preferences.string(forKey: MenuActivity.displayKey).flatMap(MenuActivity.Display.init(rawValue:))
        var images: [String: NSImage] = [:]
        for (index, group) in activity.groups(for: display ?? .activityOnly).enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            if let heading = group.heading {
                menu.addItem(.sectionHeader(title: truncated(singleLine(heading))))
                if group.entries.isEmpty { add("No open sessions", nil) }
            }
            for entry in group.entries {
                let appearance = ActivityAppearance(entry.activity)
                if images[appearance.symbol] == nil {
                    // A single palette color hides the exclamation mark inside the speech bubble.
                    let palette = entry.activity == .waitingOnUser ? [NSColor.black, appearance.tint] : [appearance.tint]
                    images[appearance.symbol] = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: appearance.label)?
                        .withSymbolConfiguration(.init(paletteColors: palette))
                }
                let title = singleLine("\(entry.workspace) · \(entry.name)")
                let id = entry.id.dropFirst("Flock/".count)
                let row = add(truncated(group.heading == nil ? title : singleLine(entry.name)), #selector(openApp),
                              link: URL(string: "\(FlockIPC.installation.scheme)://session/\(id)"))
                row.image = images[appearance.symbol]
                #if compiler(>=6.4)
                if #available(macOS 27.0, *) { row.preferredImageVisibility = .visible }
                #endif
                row.toolTip = "\(appearance.label) · \(title)"
                row.setAccessibilityLabel("\(title), \(appearance.label)")
            }
        }
        menu.addItem(.separator())
        add("Open \(appName)", #selector(openApp))
        add("Settings…", #selector(openApp), link: URL(string: "\(FlockIPC.installation.scheme)://settings"))
        menu.addItem(.separator())
        let running = runningApp != nil
        if running { add("Quit \(appName)", #selector(quit)) }
        add(running ? "Quit \(appName) and Stop Background Service…" : "Stop Background Service…", #selector(stop))
    }

    @objc private func openApp(_ sender: NSMenuItem) {
        let url = sender.representedObject as? URL
        Task {
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                if let url {
                    try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
                } else {
                    try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
                }
            } catch { report("Couldn’t open Flock", error.localizedDescription) }
        }
    }

    @objc private func quit() {
        if runningApp?.terminate() == false { report("Couldn’t quit Flock", "Flock declined the quit request.") }
    }

    @objc private func stop() {
        guard !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            let current = await engine.menuActivity
            let alert = NSAlert()
            alert.messageText = "Stop the Flock Background Service?"
            let counts = current.activeCount == 0 ? "" : "\(current.working.count) working, \(current.waiting.count) waiting. "
            let quitNotice = runningApp == nil ? "" : "Flock will quit. "
            alert.informativeText = counts + quitNotice + "Active sessions may be interrupted.\n\n"
                + "Open Flock to restart the service. The separate Codex service will keep running."
            alert.addButton(withTitle: "Stop Service").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard await saveBeforeStopping() else { return }
            // A connected window app would automatically register the service again.
            if let runningApp {
                guard runningApp.terminate() else {
                    report("Couldn’t stop the background service", "Flock declined the quit request.")
                    return
                }
                let deadline = ContinuousClock.now + .seconds(10)
                while !runningApp.isTerminated && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard runningApp == nil else {
                report("Couldn’t stop the background service", "Flock is still running.")
                return
            }
            guard await saveBeforeStopping() else { return }
            do {
                let result = try await AgentCLI.execute(
                    executable.path, ["--unregister-agent"], directory: app.path, timeout: 15, includeErrors: true
                )
                if result.status != 0 {
                    let reason = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    report("Couldn’t stop the background service", reason.isEmpty ? "Exit code \(result.status)" : reason)
                }
            } catch { report("Couldn’t stop the background service", error.localizedDescription) }
        }
    }

    private func saveBeforeStopping() async -> Bool {
        do {
            try await engine.savePendingChanges()
            return true
        } catch {
            report("Couldn’t save sessions", error.localizedDescription)
            return false
        }
    }

    private func report(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate()
        alert.runModal()
    }
}
