import AgentKit
@testable import HerdrViewUI
import HerdrKit
import ShellKit
import SwiftUI

/// Screenshots of one window showing the Claude pane in two chat splits and the shell pane in two terminal splits,
/// at laptop and large display sizes, light and dark. The first chat split and the last terminal split control their
/// panes; the other copies mirror them read-only.
@MainActor
enum MirrorShots {
    static func run(directory: URL) {
        let sizes: [(name: String, size: CGSize)] = [
            ("laptop", CGSize(width: 1512, height: 900)), ("large", CGSize(width: 2560, height: 1400)),
        ]
        for (name, size) in sizes {
            for dark in [false, true] {
                let url = directory.appending(path: "mirror-\(name)-\(dark ? "dark" : "light").png")
                let (view, model) = window(dark: dark)
                // Like the app, the window is at least as wide as the sidebar and every split at its minimum.
                let width = max(size.width, sidebarWidth + model.minimumDetailWidth(of: model.layout).rounded(.up))
                Snapshot.write(view, size: CGSize(width: width, height: size.height), dark: dark, to: url, settle: .milliseconds(1500))
                print(url.path)
            }
        }
    }

    private static let sidebarWidth = SplitShellController.sidebarIdeal

    private static func window(dark: Bool) -> (some View, WindowModel) {
        let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
        services.start()
        let model = WindowModel(services: services)
        let shell = PaneID(rawValue: "w1:p1")
        var layout = SplitLayout(pane: SampleChat.pane)
        layout.addSplit(showing: SampleChat.pane)
        layout.addSplit(showing: shell, mode: .terminal)
        layout.addSplit(showing: shell, mode: .terminal)
        let lastTerminal = layout.splits[3].id
        layout.focus(layout.splits[0].id)
        model.layout = layout
        model.isRestored = true
        // Seen as the column order: chat controlled left, chat mirror, terminal mirror, terminal controlled right.
        precondition(model.layout.controls(lastTerminal))
        return (WindowShell(model: model).environment(services), model)
    }
}
