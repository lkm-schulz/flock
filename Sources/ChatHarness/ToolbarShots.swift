import AgentKit
@testable import HerdrViewUI
import ClaudeKit
import HerdrKit
import ShellKit
import SwiftUI
import TestSupport
import ThemeKit

/// Screenshots of the toolbar band over split content: windows short enough that the transcript scrolls, with the chat
/// at its end so earlier messages sit under the toolbar; one split (chat) and three splits (chat, terminal, chat), light
/// and dark, sidebar expanded and collapsed to strips; one split showing a subagent transcript at its end, light and dark;
/// three terminal splits of a Claude pane with a long title (mode picker, every button) at the toolbar section minimum
/// (`SplitShellController.columnMinimum`), light and dark.
@MainActor
enum ToolbarShots {
    static func run(directory: URL) {
        for splits in [1, 3] {
            for sidebar in [SidebarMode.expanded, .dock] {
                for dark in [false, true] {
                    let view = window(splits: splits, dark: dark, sidebar: sidebar)
                    let url = directory.appending(path: "toolbar-\(splits)-\(sidebar)-\(dark ? "dark" : "light").png")
                    Snapshot.write(
                        view, size: CGSize(width: splits == 1 ? 1100 : 1700, height: 520), dark: dark, to: url,
                        settle: .milliseconds(1500)
                    )
                    print(url.path)
                }
            }
        }
        for dark in [false, true] {
            let view = window(splits: 1, dark: dark, sidebar: .expanded, subagent: "ag-impl")
            let url = directory.appending(path: "toolbar-subagent-\(dark ? "dark" : "light").png")
            Snapshot.write(view, size: CGSize(width: 1100, height: 520), dark: dark, to: url, settle: .milliseconds(3000))
            print(url.path)
        }
        for dark in [false, true] {
            let (view, width) = minimumWindow(dark: dark)
            let url = directory.appending(path: "toolbar-minimum-\(dark ? "dark" : "light").png")
            Snapshot.write(view, size: CGSize(width: width, height: 360), dark: dark, to: url, settle: .milliseconds(1500))
            print(url.path)
        }
    }

    /// Window at its minimum width with three terminal splits of the sample Claude pane, sidebar collapsed; an 8 pt
    /// terminal font keeps the terminal minimum under the toolbar section minimum, so every split sits at the latter.
    private static func minimumWindow(dark: Bool) -> (some View, CGFloat) {
        var theme: ThemeKit.Theme = dark ? .vesper : .system
        theme.codeFont.size = 8
        let services = SampleChat.services(request: nil, theme: theme)
        let session = services.session as! FakeHerdrSessionStore
        // A title longer than any section, which has to truncate.
        for index in session.snapshot.panes.indices where session.snapshot.panes[index].id == SampleChat.pane {
            session.snapshot.panes[index].label = "Investigate the flaky parser integration tests"
        }
        services.start()
        let model = WindowModel(services: services)
        var layout = SplitLayout(pane: SampleChat.pane)
        layout.setMode(.terminal, of: layout.splits[0].id)
        layout.addSplit(showing: SampleChat.pane, mode: .terminal)
        layout.addSplit(showing: SampleChat.pane, mode: .terminal)
        layout.focus(layout.splits[1].id)
        model.layout = layout
        model.restoreSidebar(.dock)
        model.isRestored = true
        // The theme store loads after this returns, so `WindowShell.minimumWidth` still sees the 13 pt default font here.
        let width = 3 * SplitShellController.columnMinimum + 2 * SplitShellController.columnDivider
        return (WindowShell(model: model).environment(services), width)
    }

    private static func window(splits: Int, dark: Bool, sidebar: SidebarMode, subagent: String? = nil) -> some View {
        let services = subagent == nil
            ? SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            : SampleChat.services(
                request: nil, theme: dark ? .vesper : .system, records: SubagentShots.records,
                subagentActivity: FakeSubagentActivitySource(
                    initial: [:],
                    // The sample chat as the transcript of the subagent: long enough to scroll under the toolbar.
                    transcripts: [TranscriptID(session: SampleChat.session, subagent: subagent ?? ""): SampleChat.records]
                )
            )
        let (view, model) = DockShots.window(splits: splits, dark: dark, sidebar: sidebar, services: services)
        if let subagent {
            let location = TranscriptNavigation.Location(split: model.layout.splits[0].id, pane: SampleChat.pane)
            model.transcripts.select(TranscriptNavigation.Selection(session: SampleChat.agentSession, subagent: subagent), at: location)
        }
        return view
    }
}
