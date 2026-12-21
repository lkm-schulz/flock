import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import SwiftUI
import TestSupport
import ThemeKit

/// Sidebar of a Codex pane whose Herdr status disagrees with the app-server (`docs/research/codex.md` Q13), with no
/// chat open: subagents working after the root turn (Herdr `idle`), an async question during the turn (Herdr
/// `blocked`, root thread active without flag), an approval (root thread active with `waitingOnApproval`), and the
/// same subagent scene without a daemon, where the row falls back to the Herdr status. Prints the activity of the pane
/// as the split title shows it. Light and dark.
@MainActor
enum SidebarPhaseShots {
    private struct Scene {
        let name: String
        /// Herdr agent status of the pane.
        let herdr: String
        /// Root thread status; nil: the daemon holds no thread.
        let root: JSONValue?
        let childActive: Bool
    }

    private static let scenes = [
        Scene(name: "subagents", herdr: "idle", root: ["type": "idle"], childActive: true),
        Scene(name: "async-question", herdr: "blocked", root: ["type": "active", "activeFlags": []], childActive: false),
        Scene(name: "approval", herdr: "blocked", root: ["type": "active", "activeFlags": ["waitingOnApproval"]], childActive: false),
        Scene(name: "no-daemon", herdr: "idle", root: nil, childActive: true),
    ]

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scene in scenes {
            for dark in [false, true] {
                run(scene, dark: dark, directory: directory)
            }
        }
    }

    private static func run(_ scene: Scene, dark: Bool, directory: URL) {
        let root = CodexShots.thread, child = CodexShots.runningChild
        let transport = FakeCodexTransport { method, params in
            switch method {
            case "thread/loaded/list":
                return .result(["data": scene.root == nil ? [] : [.string(root), .string(child)]])
            case "thread/read" where params["threadId"]?.stringValue == root:
                return .result(["thread": ["id": .string(root), "threadSource": "user", "cwd": "/Users/demo/app", "status": scene.root ?? .null]])
            case "thread/read":
                return .result(["thread": [
                    "id": .string(child), "threadSource": "subAgent", "parentThreadId": .string(root),
                    "status": ["type": scene.childActive ? "active" : "idle"],
                ]])
            default: return .result([:])
            }
        }
        let client = CodexClient(transport: transport, log: { _ in })
        defer { client.stop() }
        let codex = CodexIntegration(codexHome: URL(filePath: "/nonexistent"), client: client, herdr: nil)
        let store = FakeHerdrSessionStore(snapshot: CodexShots.snapshot(session: root, status: scene.herdr))
        let services = AppServices(
            session: store, commands: FakeHerdrCommands(), agents: AgentRegistry([codex]), keymaps: FakeKeymapSource(),
            terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
            statuslines: InMemoryStatuslineStore(), markdown: TextKitMarkdownRenderer(), channel: .dev
        )
        services.start()
        let model = WindowModel(services: services)
        model.isRestored = true
        let view = NavigationSplitView {
            Sidebar(model: model).navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 420)
        } detail: { Color.clear }
        let url = directory.appending(path: "sidebar-phase-\(scene.name)-\(dark ? "dark" : "light").png")
        Snapshot.write(view.environment(services), size: CGSize(width: 520, height: 420), dark: dark, to: url, settle: .milliseconds(1200))
        if let pane = store.snapshot.pane(SampleChat.pane) {
            print(url.path, "herdr:", scene.herdr, "title activity:", ActivityIcon.label(model.activity(of: pane)))
        }
    }
}
