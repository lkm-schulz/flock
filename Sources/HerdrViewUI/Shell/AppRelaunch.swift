import AppKit
import os
import ShellKit
import SwiftUI

/// Sidebar footer row shown while a newer build is installed over the running one.
struct UpdateNotice: View {
    let build: BuildVersion
    @Environment(AppServices.self) private var services

    var body: some View {
        // Side by side while the text fits on one line, else the button drops below a wrapping text.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                label.lineLimit(1)
                Spacer(minLength: 4)
                relaunch
            }
            VStack(alignment: .leading, spacing: 6) {
                label.fixedSize(horizontal: false, vertical: true)
                relaunch
            }
        }
        .font(.callout)
    }

    private var label: some View {
        Label("New version installed", systemImage: "arrow.down.circle")
            .foregroundStyle(.secondary)
            .help("Build \(build.description)")
    }

    private var relaunch: some View {
        Button("Relaunch") {
            do { try AppRelaunch.relaunch(services: services) } catch { services.report(error, from: "Relaunch") }
        }
        .controlSize(.small)
    }
}

/// Quits the app and opens the bundle at its launch path again, so a build installed over the running one starts
/// with the open windows restored.
///
/// macOS discards the window state of an app quit after its bundle was replaced. An app-domain
/// `NSQuitAlwaysKeepsWindows` for that quit prevents this in isolated checks, but not in the long-running release app,
/// so Relaunch also saves every window (`RelaunchWindows`) and the next launch reopens them when macOS restored no
/// window state.
@MainActor
public enum AppRelaunch {
    private static let keepWindowsKey = "NSQuitAlwaysKeepsWindows"
    /// Set when `quit` wrote `keepWindowsKey`, so `finishRelaunch` removes only a value the app wrote itself.
    private static let markerKey = "HerdrViewRelaunchKeepsWindows"
    /// JSON of the windows `quit` saved (`RelaunchWindows.encode`).
    private static let windowsKey = "HerdrViewRelaunchWindows"
    /// AppKit logs its quit decision (`discardAllPersistentStateAndClose` or `flushPersistentStateAndClose`) right
    /// after the inputs `quit` logs.
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.herdrview.HerdrView", category: "relaunch"
    )
    /// Set when AppKit decoded saved window state during this launch.
    private static var restoredState = false

    /// Starts a helper that opens the bundle once this process has exited, then quits (`quit`).
    /// Throws when the helper cannot start; the app keeps running then.
    public static func relaunch(services: AppServices) throws {
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sh")
        // Waits at most 30 s, so a cancelled quit never reopens the app whenever it exits later.
        helper.arguments = [
            "-c",
            """
            i=0
            while kill -0 "$0" 2>/dev/null; do
              i=$((i + 1)); [ "$i" -gt 150 ] && exit 0
              sleep 0.2
            done
            exec /usr/bin/open "$1"
            """,
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        try helper.run()
        quit(saving: services.windows)
    }

    /// Saves the open windows and writes the keep-windows override for the next launch, then terminates the app.
    static func quit(saving windows: WindowDirectory) {
        let defaults = UserDefaults.standard
        let saved = windows.relaunchWindows
        do {
            defaults.set(try RelaunchWindows.encode(saved), forKey: windowsKey)
        } catch {
            logger.error("Relaunch saved no windows: \(error.localizedDescription, privacy: .public)")
        }
        let explicit = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0)?[keepWindowsKey] }
        if explicit == nil {
            defaults.set(true, forKey: keepWindowsKey)
            defaults.set(true, forKey: markerKey)
        }
        let global = defaults.persistentDomain(forName: UserDefaults.globalDomain)?[keepWindowsKey]
        let inputs = [
            "saved windows: \(saved.count)",
            "app domain before: \(String(describing: explicit))",
            "effective: \(String(describing: defaults.object(forKey: keepWindowsKey)))",
            "global: \(String(describing: global))",
            "event: \(String(describing: NSApp.currentEvent?.type))",
            "modifiers: \(NSEvent.modifierFlags.rawValue)",
        ].joined(separator: ", ")
        logger.notice("Relaunch quits with \(inputs, privacy: .public)")
        NSApplication.shared.terminate(nil)
    }

    /// Records that AppKit decoded saved window state; call from `application(_:didDecodeRestorableState:)`.
    public static func noteRestoredState() { restoredState = true }

    /// Call once launch finished, after window restoration: removes the keep-windows override and the saved windows,
    /// and reopens the saved windows when AppKit restored no window state.
    public static func finishRelaunch(services: AppServices) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: markerKey) {
            defaults.removeObject(forKey: keepWindowsKey)
            defaults.removeObject(forKey: markerKey)
        }
        guard let data = defaults.data(forKey: windowsKey) else { return }
        defaults.removeObject(forKey: windowsKey)
        let saved = RelaunchWindows.decode(data) ?? []
        logger.notice(
            "Relaunch finished: macOS restored state \(restoredState, privacy: .public), saved windows \(saved.count, privacy: .public)"
        )
        // Flock reopens unclaimed windows by ID from the same file used for crash recovery.
        if !restoredState, services.makeSessionWindow == nil { services.windows.reopen(saved) }
    }
}
