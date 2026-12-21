import Foundation
import HerdrKit
import ShellKit
import Testing

struct RelaunchWindowsTests {
    private func window(_ pane: String, collapsed: Bool = false) -> RelaunchWindow {
        let layout = SplitLayout(columns: [(PaneID(rawValue: pane), .chat), (PaneID(rawValue: pane + "b"), .terminal)])
        return RelaunchWindow(layout: layout, sidebarCollapsed: collapsed, sidebarWidth: 300)
    }

    @Test func savedWindowsFillReplaceableWindowsThenOpenNewOnes() {
        let saved = [window("w1:p1"), window("w1:p2"), window("w1:p3")]
        let launch = UUID()
        #expect(RelaunchWindows.place(saved, replaceable: [launch]) == [
            .adopt(saved[0], window: launch), .newWindow(saved[1]), .newWindow(saved[2]),
        ])
    }

    @Test func surplusReplaceableWindowsStayUntouched() {
        let saved = [window("w1:p1")]
        let first = UUID(), second = UUID()
        #expect(RelaunchWindows.place(saved, replaceable: [first, second]) == [.adopt(saved[0], window: first)])
    }

    @Test func roundTripKeepsLayoutAndSidebar() throws {
        let saved = [window("w1:p1", collapsed: true), window("w2:p1")]
        #expect(RelaunchWindows.decode(try RelaunchWindows.encode(saved)) == saved)
    }

    @Test func foreignDataDecodesToNil() {
        #expect(RelaunchWindows.decode(Data("{}".utf8)) == nil)
    }
}
