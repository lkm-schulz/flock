import AgentKit
@testable import HerdrViewUI
import HerdrKit
import ShellKit
import TestSupport
import SwiftUI

/// Screenshots of the collapsed sidebar (`SplitDock`): status strips, and the dock open over one split, with one and
/// three splits, at laptop and large display sizes, light and dark; three splits at the minimum window width, docked and
/// expanded; frame sequences of the dock opening and closing, with the dock animation slowed down to `slowSeconds`.
/// Mouse moved events sent to an offscreen window reach no tracking area, so the harness opens the dock through the
/// model.
@MainActor
enum DockShots {
    static let slowSeconds = 2.0

    static func run(directory: URL) {
        let sizes: [(name: String, size: CGSize)] = [
            ("laptop", CGSize(width: 1512, height: 900)), ("large", CGSize(width: 2560, height: 1400)),
        ]
        // The dock closes after its hold, so that scene settles for less time than the hold lasts.
        let scenes: [(name: String, settle: Duration, open: Bool)] = [
            ("strip", .milliseconds(1500), false), ("dock", .milliseconds(900), true),
        ]
        for splits in [1, 3] {
            for (sizeName, size) in sizes {
                for scene in scenes {
                    for dark in [false, true] {
                        let (view, model) = window(splits: splits, dark: dark)
                        let url = directory.appending(
                            path: "\(scene.name)-\(splits)-\(sizeName)-\(dark ? "dark" : "light").png"
                        )
                        Snapshot.write(
                            view, size: size, dark: dark, to: url, settle: scene.settle,
                            prepare: { _ in if scene.open { open(model) } }
                        )
                        print(url.path)
                    }
                }
            }
        }
        // Strip with a pane of every status: needs input, working, done, idle, unknown, shell.
        for dark in [false, true] {
            let (view, _) = window(splits: 1, dark: dark, snapshot: statesSnapshot)
            let url = directory.appending(path: "strip-states-\(dark ? "dark" : "light").png")
            Snapshot.write(view, size: CGSize(width: 1512, height: 900), dark: dark, to: url, settle: .milliseconds(1500))
            print(url.path)
        }
        // New Split without room on the screen: splits added until the window cannot grow, then the command.
        for dark in [false, true] {
            let (view, model) = window(splits: 1, dark: dark)
            let url = directory.appending(path: "no-room-\(dark ? "dark" : "light").png")
            Snapshot.write(view, size: CGSize(width: 1512, height: 900), dark: dark, to: url, settle: .milliseconds(1500)) { host in
                guard let window = host.window else { return }
                model.attach(to: window)
                for _ in 0 ..< 12 where model.changeLayoutWithRoom({ $0.addSplit(showing: SampleChat.pane) }) {}
                model.perform(.newSplit)
                print("no-room: \(model.layout.splits.count) splits, error: \(model.commandError ?? "none")")
            }
            print(url.path)
        }
        // Three splits at the minimum window width: each split at its minimum, with strips, and with the sidebar
        // expanded at its minimum.
        for sidebar in [SidebarMode.dock, .expanded] {
            for dark in [false, true] {
                let (view, model) = window(splits: 3, dark: dark, sidebar: sidebar)
                let url = directory.appending(path: "minimum-3-\(sidebar)-\(dark ? "dark" : "light").png")
                let width = WindowShell.minimumWidth(of: model).rounded(.up)
                Snapshot.write(view, size: CGSize(width: width, height: 900), dark: dark, to: url, settle: .milliseconds(1500))
                print(url.path)
            }
        }
        let normal = SplitDock.seconds
        SplitDock.seconds = slowSeconds
        defer { SplitDock.seconds = normal }
        for dark in [false, true] {
            let (view, model) = window(splits: 3, dark: dark)
            let urls = Snapshot.writeFrames(
                view, size: CGSize(width: 1512, height: 900), dark: dark,
                base: directory.appending(path: "dock-open-\(dark ? "dark" : "light")"),
                frames: 12, interval: .seconds(slowSeconds / 6), action: { open(model) }
            )
            urls.forEach { print($0.path) }
        }
    }

    /// Opens the dock over the focused split, as a pane change in it does.
    private static func open(_ model: WindowModel) {
        model.updateReveal { $0.navigated(model.layout.focused, at: $1) }
    }

    /// Window as `RootView` builds it, sidebar collapsed to strips unless `sidebar` says otherwise: the sample chat, and
    /// for three splits a terminal split of the shell pane and a read-only copy of the chat; the middle split has focus.
    /// `services` replaces the sample services of `dark` and `snapshot`; the window starts them.
    static func window(
        splits: Int, dark: Bool, sidebar: SidebarMode = .dock, snapshot: SessionSnapshot? = nil,
        services: AppServices? = nil
    ) -> (some View, WindowModel) {
        let services = services ?? SampleChat.services(request: nil, theme: dark ? .vesper : .system, snapshot: snapshot)
        services.start()
        let model = WindowModel(services: services)
        var layout = SplitLayout(pane: SampleChat.pane)
        if splits == 3 {
            layout.addSplit(showing: PaneID(rawValue: "w1:p1"), mode: .terminal)
            layout.addSplit(showing: SampleChat.pane)
            layout.focus(layout.splits[1].id)
        }
        model.layout = layout
        model.restoreSidebar(sidebar)
        model.isRestored = true
        return (WindowShell(model: model).environment(services), model)
    }

    /// Sample snapshot plus Claude panes blocked, done, idle and of unknown status in the tab of the sample chat.
    private static var statesSnapshot: SessionSnapshot {
        var snapshot = Fixtures.snapshot
        let tab = TabID(rawValue: "w1:t2")
        for (index, status) in [AgentStatus.blocked, .done, .idle, .unknown].enumerated() {
            let pane = Pane(
                id: PaneID(rawValue: "w1:p\(index + 3)"), terminalID: TerminalID(rawValue: "term_\(index + 3)"),
                workspaceID: "w1", tabID: tab, label: nil, cwd: "/src/app", agent: "claude"
            )
            snapshot.panes.append(pane)
            snapshot.agents.append(Agent(
                id: pane.id, terminalID: pane.terminalID, workspaceID: pane.workspaceID, tabID: tab, agent: "claude",
                name: "\(status)", status: status
            ))
        }
        return snapshot
    }
}
