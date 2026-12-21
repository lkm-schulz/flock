import AgentKit
import AppKit
@testable import CodexKit
import Foundation
@testable import HerdrViewUI
import KeymapKit
import ShellKit
import SwiftUI
import TestSupport

/// Codex keymap from `config.toml` of a temporary Codex home, light and dark:
/// - Settings › Shortcuts with the Codex rows and the Codex config issues (a reserved key, an unknown action).
/// - The Codex agent menu items with the shortcut labels `AgentMenu` shows, printed (a `Commands` menu has no
///   offscreen view).
enum CodexKeymapShots {
    static let config = """
    [tui.keymap.global]
    open_external_editor = ["f6", "leader e"]
    copy = "ctrl-c"
    no_such_action = "f1"

    [tui.keymap.editor]
    move_up = ["up", "alt-k"]
    """

    @MainActor static func run(directory: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "codex-keymap-shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for dark in [false, true] {
            let home = root.appending(path: "codex-\(dark)")
            do {
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                try Data(config.utf8).write(to: home.appending(path: "config.toml"))
            } catch {
                print("codex-keymap-shots: \(error)")
                exit(1)
            }
            let services = services(home: home, root: root, dark: dark)
            services.start()
            let url = directory.appending(path: "settings-shortcuts-codex-\(dark ? "dark" : "light").png")
            Snapshot.write(
                ShortcutsSettings().environment(services), size: CGSize(width: 760, height: 1400), dark: dark, to: url,
                settle: .milliseconds(1000), prepare: scrollToCodexRows
            )
            print(url.path)
            if !dark { printMenu(services) }
        }
    }

    /// Scrolls the table to its end, where the Codex rows are.
    @MainActor private static func scrollToCodexRows(_ host: NSView) {
        var views = [host]
        while let view = views.popLast() {
            if let table = view as? NSTableView {
                table.scrollRowToVisible(table.numberOfRows - 1)
                return
            }
            views += view.subviews
        }
    }

    @MainActor private static func printMenu(_ services: AppServices) {
        guard let keymap = services.agentKeymap(for: .codex) else {
            print("codex-keymap-shots: no Codex keymap")
            exit(1)
        }
        let bindings = ShellKeyBindings(keymap: .herdrDefaults)
        print("Codex agent menu items:")
        for item in keymap.menuItems {
            let label = keymap.reachableSequences(named: item.name, chat: services.chatKeymap, bindings: bindings)
                .map { $0.map { MacKeyEquivalent($0).description }.joined(separator: " ") }.joined(separator: ", ")
            print("  \(item.title)\(label.isEmpty ? "" : "    \(label)")")
        }
        print("Codex keymap issues:")
        for issue in keymap.issues { print("  \(issue.severity): \(issue.message)") }
    }

    @MainActor private static func services(home: URL, root: URL, dark: Bool) -> AppServices {
        let store = FakeHerdrSessionStore(snapshot: Fixtures.snapshot)
        let codex = CodexIntegration(
            codexHome: home, client: CodexClient(transport: FakeCodexTransport(), log: { _ in }), herdr: nil
        )
        return AppServices(
            session: store, commands: FakeHerdrCommands(), agents: AgentRegistry([codex]), keymaps: FakeKeymapSource(),
            terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
            statuslines: InMemoryStatuslineStore(),
            chatKeymaps: FileChatKeymapStore(url: root.appending(path: "chat-keys-\(dark).json")),
            markdown: TextKitMarkdownRenderer(), channel: .release
        )
    }
}
