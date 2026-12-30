import Foundation
import HerdrKit
import ShellKit
import Testing

@Suite struct LinkRouterTests {
    private let p1 = PaneID(rawValue: "w1:p1")
    private let p2 = PaneID(rawValue: "w1:p2")
    private let p3 = PaneID(rawValue: "w1:p3")
    private let front = UUID()
    private let back = UUID()

    private func split(_ panes: PaneID...) -> AppURL {
        .split(panes.map { AppURL.SplitRequest(pane: $0, mode: .terminal) })
    }

    private func columns(_ placement: LinkPlacement) -> [PaneID?] {
        switch placement {
        case let .adopt(layout, _), let .newWindow(layout): layout.splits.map(\.pane)
        default: []
        }
    }

    @Test func workspaceDraftTargetsSourceOrReceivingWindow() throws {
        let source = UUID().uuidString, destination = UUID().uuidString
        let workspace = WorkspaceID(rawValue: "Flock/" + destination)
        let layout = SplitLayout(pane: PaneID(rawValue: "Flock/" + source))
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p1), replaceable: false),
            LinkWindow(id: back, layout: layout, replaceable: false),
        ]
        let url = try #require(URL(string: "flock://workspace/\(destination)"))
        #expect(throws: AppURLError.self) { try AppURL(url) }
        let external = try AppURL(url, flock: true)
        #expect(LinkRouter.place(external, windows: windows, receiver: front) == .draft(workspace, window: front, split: nil))
        let internalLink = try AppURL(url.appending(queryItems: [.init(name: "from", value: source)]), flock: true)
        #expect(LinkRouter.place(internalLink, windows: windows, receiver: front) == .draft(workspace, window: back, split: layout.focused))
    }

    @Test func launchTargetsTerminalAfterFocusMoves() throws {
        let source = UUID().uuidString, destination = UUID().uuidString
        let terminal = PaneID(rawValue: "Flock/" + source)
        let session = PaneID(rawValue: "Flock/" + destination)
        let url = try #require(URL(string: "flock://session/\(destination)?from=\(source)"))
        let link = try AppURL(url, flock: true)
        var layout = SplitLayout(pane: terminal)
        let split = layout.focused
        layout.addSplit(showing: p1)
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p2), replaceable: false),
            LinkWindow(id: back, layout: layout, replaceable: false),
        ]
        #expect(LinkRouter.place(link, windows: windows, receiver: front) == .launch(session, window: back, split: split))
        #expect(LinkRouter.place(link, windows: [windows[0]], receiver: front) == .reveal(session, window: front))
    }

    @Test func splitOpensNewWindowWhenEveryWindowShowsUserLayouts() {
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p3), replaceable: false),
            LinkWindow(id: back, layout: SplitLayout(columns: [(p1, .chat), (p2, .chat)]), replaceable: false),
        ]
        let placement = LinkRouter.place(split(p1, p2), windows: windows, receiver: front)
        guard case .newWindow = placement else { Issue.record("expected new window, got \(placement)"); return }
        #expect(columns(placement) == [p1, p2])
    }

    @Test func splitFocusesWindowShowingExactlyTheColumns() {
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p3), replaceable: true),
            LinkWindow(id: back, layout: SplitLayout(columns: [(p1, .terminal), (p2, .terminal)]), replaceable: false),
        ]
        #expect(LinkRouter.place(split(p1, p2), windows: windows, receiver: front) == .focus(window: back))
    }

    @Test func splitWithOtherModesIsNotAMatch() {
        let windows = [LinkWindow(id: back, layout: SplitLayout(columns: [(p1, .chat), (p2, .chat)]), replaceable: false)]
        guard case .newWindow = LinkRouter.place(split(p1, p2), windows: windows, receiver: back) else {
            Issue.record("expected new window"); return
        }
    }

    @Test func replaceableReceiverAdoptsLayout() {
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p3), replaceable: true),
            LinkWindow(id: back, layout: SplitLayout(), replaceable: true),
        ]
        let placement = LinkRouter.place(split(p1, p2), windows: windows, receiver: back)
        guard case .adopt(_, back) = placement else { Issue.record("expected adopt by receiver, got \(placement)"); return }
        #expect(columns(placement) == [p1, p2])
    }

    @Test func otherReplaceableWindowAdoptsWhenReceiverShowsUserLayout() {
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(pane: p3), replaceable: false),
            LinkWindow(id: back, layout: SplitLayout(pane: p3), replaceable: true),
        ]
        guard case .adopt(_, back) = LinkRouter.place(split(p1), windows: windows, receiver: front) else {
            Issue.record("expected adopt by replaceable window"); return
        }
    }

    @Test func openRevealsPaneInOwningWindow() {
        let windows = [
            LinkWindow(id: front, layout: SplitLayout(), replaceable: true),
            LinkWindow(id: back, layout: SplitLayout(columns: [(p1, .chat), (p2, .chat)]), replaceable: false),
        ]
        #expect(LinkRouter.place(.open(p2), windows: windows, receiver: front) == .reveal(p2, window: back))
    }

    @Test func linkWithoutWindowsOpensNewWindow() {
        let placement = LinkRouter.place(.open(p1), windows: [], receiver: nil)
        guard case .newWindow = placement else { Issue.record("expected new window"); return }
        #expect(columns(placement) == [p1])
    }

    @Test func settingsLinkOpensSettings() {
        #expect(LinkRouter.place(.settings(.appearance), windows: [], receiver: nil) == .settings(.appearance))
    }
}
