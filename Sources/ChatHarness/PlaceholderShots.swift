import AgentKit
@testable import HerdrViewUI
import HerdrKit
import ShellKit
import SwiftUI
import TerminalKit
import TestSupport
import ThemeKit

/// Screenshots of the split placeholders (`ChatView`: agent starting, no agent session, no agent; `TerminalPaneView`:
/// terminal closed over a stale screen) with the System theme, a palette theme and a translucent window, light and dark.
/// The placeholder background has to fill the whole split, and no stale terminal text may show through.
@MainActor
enum PlaceholderShots {
    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var translucent = ThemeKit.Theme.vesper
        translucent.backgroundOpacity = 0.7
        translucent.backgroundBlur = false
        let themes: [(name: String, light: ThemeKit.Theme, dark: ThemeKit.Theme)] = [
            ("system", .system, .system), ("palette", .fjord, .vesper), ("translucent", translucent, translucent),
        ]
        // The session counts as missing only after `SessionWait.timeout`.
        let scenes: [(name: String, pane: PaneID, settle: Duration)] = [
            ("starting", SampleChat.pane, .milliseconds(800)),
            ("no-agent", PaneID(rawValue: "w1:p1"), .milliseconds(800)),
            ("missing", SampleChat.pane, .seconds(SessionWait.timeout + 1)),
        ]
        for scene in scenes {
            for theme in themes where scene.name != "missing" || theme.name == "palette" {
                for dark in [false, true] {
                    let current = dark ? theme.dark : theme.light
                    let services = SampleChat.services(request: nil, theme: current, snapshot: sessionlessSnapshot)
                    services.start()
                    let url = directory.appending(path: "placeholder-\(scene.name)-\(theme.name)-\(dark ? "dark" : "light").png")
                    Snapshot.write(
                        ChatView(pane: scene.pane).windowTranslucency(current).environment(services),
                        size: CGSize(width: 1100, height: 700), dark: dark, to: url, settle: scene.settle
                    )
                    print(url.path)
                }
            }
        }
        for theme in themes {
            for dark in [false, true] {
                let current = dark ? theme.dark : theme.light
                let terminals = FakeTerminalFeedFactory(ending: .closed(reason: "connection lost"))
                let services = SampleChat.services(request: nil, theme: current, terminals: terminals)
                services.start()
                let url = directory.appending(path: "placeholder-terminal-closed-\(theme.name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    TerminalPaneView(pane: PaneID(rawValue: "w1:p1")).windowTranslucency(current).environment(services),
                    size: CGSize(width: 1100, height: 700), dark: dark, to: url, settle: .milliseconds(800)
                )
                print(url.path)
            }
        }
    }

    /// The fixture snapshot before Claude Code in `w1:p2` reported its session ID.
    static var sessionlessSnapshot: SessionSnapshot {
        let session = #""agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"11111111-2222-3333-4444-555555555555"},"#
        let json = Fixtures.snapshotJSON.replacingOccurrences(of: session, with: "")
        return try! JSONValue.parse(Data(json.utf8))["snapshot"]!.decode(SessionSnapshot.self)
    }
}
