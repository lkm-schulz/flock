import AgentKit
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import TestSupport
import SwiftUI

/// Screenshots of the command bar over a window with four workspaces, light and dark: empty query (needs attention,
/// recent, create), typed query, scope on a workspace (A3), commands, the bar over a new empty split, the bar moved back to the
/// left split, and the bar over the middle of three splits, focused by key or opened by the button of the split.
@MainActor
enum CommandBarShots {
    static func run(directory: URL) {
        // Two splits need more than 1100 pt (sidebar plus two chat minimums), three more than 1400; a window grows for
        // them.
        let scenes: [(name: String, width: CGFloat, prepare: (WindowModel) -> Void)] = [
            ("command-bar-empty", 1100, { $0.perform(.quickSwitch) }),
            ("command-bar-typed", 1100, { model in
                model.perform(.quickSwitch)
                model.setCommandBarQuery("ra")
            }),
            ("command-bar-scoped", 1100, { model in
                model.perform(.quickSwitch)
                model.setCommandBarQuery("api")
                model.selectCommandBarItem(.workspace("w2"))
                _ = model.commandBarKey(.tab)
            }),
            ("command-bar-commands", 1100, { $0.perform(.commandPalette) }),
            ("command-bar-commands-typed", 1100, { model in
                model.perform(.commandPalette)
                model.setCommandBarQuery("split")
            }),
            ("command-bar-new-split", 1400, { $0.perform(.newSplit) }),
            // Focus moved back to the left split while the bar was open: the bar follows, the new split stays.
            ("command-bar-retarget", 1400, { model in
                model.perform(.newSplit)
                model.setCommandBarQuery("r")
                model.perform(.focusSplit(offset: -1))
            }),
            // The split frames come from the AppKit split view; the bar and the clear band sit on the middle split.
            ("command-bar-middle-split", 1800, { model in
                model.layout.addSplit(showing: PaneID(rawValue: "w4:p1"))
                model.layout.addSplit(showing: PaneID(rawValue: "w3:p2"))
                model.layout.focus(model.layout.splits[1].id)
                model.perform(.quickSwitch)
            }),
            // The command bar button of the middle split, with the right split focused: the bar opens over the middle.
            ("command-bar-middle-button", 1800, { model in
                model.layout.addSplit(showing: PaneID(rawValue: "w4:p1"))
                model.layout.addSplit(showing: PaneID(rawValue: "w3:p2"))
                model.toggleCommandBar(on: model.layout.splits[1].id)
            }),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let (view, model) = window(dark: dark)
                let url = directory.appending(path: "\(scene.name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    view, size: CGSize(width: scene.width, height: 700), dark: dark, to: url, settle: .milliseconds(900),
                    prepare: { _ in scene.prepare(model) }
                )
                print(url.path)
            }
        }
    }

    /// Four workspaces with distinct Claude pane titles; one agent waits on the user and one finished.
    private static func snapshot() -> SessionSnapshot {
        var snapshot = DragShots.sampleSnapshot()
        let titles: [String: String] = [
            "w1:p2": "Fix the parser", "w2:p2": "Rate limiter", "w3:p2": "Write the guide", "w4:p2": "Deploy runbook",
        ]
        for index in snapshot.panes.indices {
            snapshot.panes[index].label = titles[snapshot.panes[index].id.rawValue]
        }
        for index in snapshot.agents.indices {
            switch snapshot.agents[index].id.rawValue {
            case "w2:p2": snapshot.agents[index].status = .blocked
            case "w3:p2": snapshot.agents[index].status = .done
            default: break
            }
        }
        return snapshot
    }

    /// Split view as `RootView` builds it, with the command bar overlay; the window showed three panes before.
    static func window(dark: Bool) -> (some View, WindowModel) {
        let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
        (services.session as! FakeHerdrSessionStore).snapshot = snapshot()
        services.start()
        let model = WindowModel(services: services)
        for pane in ["w4:p1", "w3:p2", "w1:p1", SampleChat.pane.rawValue] { model.show(PaneID(rawValue: pane)) }
        model.isRestored = true
        let view = WindowShell(model: model).overlay { CommandBarOverlay(model: model) }
        return (view.environment(services), model)
    }
}
