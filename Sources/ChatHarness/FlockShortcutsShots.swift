import AgentKit
import AppKit
import ClaudeKit
import Foundation
@testable import HerdrViewUI
import KeymapKit
import SwiftUI
import TestSupport

/// Flock Settings › Shortcuts over a temporary shortcuts.json, prefix sequences off, light and dark:
/// - `defaults`: no edits.
/// - `conflicts`: Next Split, Next Session in Workspace, and Next Workspace share keys.
enum FlockShortcutsShots {
    private static let files: [(name: String, json: String)] = [
        ("defaults", "{}"),
        ("conflicts", #"{"window": {"next_split": ["cmd+]", "prefix+l", "ctrl+cmd+l"], "next_session": ["ctrl+cmd+l", "ctrl+cmd+j"], "next_workspace": ["ctrl+shift+l"]}}"#),
    ]

    @MainActor static func run(directory: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "flock-shortcuts-shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "flock-shortcuts-shots-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: PreferenceKey.herdrPrefixEnabled)
        defer { defaults.removePersistentDomain(forName: suite) }
        for file in files {
            for dark in [false, true] {
                let home = root.appending(path: "\(file.name)-\(dark)")
                let store = FlockShortcutStore(directory: home)
                do {
                    try store.prepare()
                    try Data(file.json.utf8).write(to: store.url)
                } catch {
                    print("flock-shortcuts-shots: \(error)")
                    exit(1)
                }
                let shortcuts = FlockShortcuts(
                    store: store, agent: { FlockAgentShortcuts(kind: $0, overrides: $1) }, importClaude: { [:] }
                )
                let services = AppServices(
                    session: FakeHerdrSessionStore(snapshot: Fixtures.snapshot), commands: FakeHerdrCommands(),
                    agents: AgentRegistry([]),
                    terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
                    statuslines: InMemoryStatuslineStore(), chatKeymaps: nil, markdown: TextKitMarkdownRenderer(),
                    channel: .release
                )
                services.flockShortcuts = shortcuts
                services.start()
                let url = directory.appending(path: "settings-flock-shortcuts-\(file.name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    FlockShortcutsSettings(shortcuts: shortcuts).environment(services).defaultAppStorage(defaults),
                    size: CGSize(width: 720, height: 1200), dark: dark, to: url, settle: .milliseconds(800)
                )
                print(url.path)
            }
        }
    }
}
