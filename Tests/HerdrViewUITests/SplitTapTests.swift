import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing

struct SplitTapTests {
    private let first = PaneID(rawValue: "w1:p1")
    private let second = PaneID(rawValue: "w1:p2")

    @Test func firstClickFocusesAndOnlyNextClickMarksSeen() {
        var layout = SplitLayout(columns: [(first, .chat), (second, .chat)])
        let right = layout.splits[1].id
        let firstClick = SplitTap(layout)
        layout.focus(right)
        #expect(!firstClick.interacts(with: layout.focusedSplit))
        let nextClick = SplitTap(layout)
        #expect(nextClick.interacts(with: layout.focusedSplit))
    }

    @Test func selectingAnotherSessionInTheSameSplitDoesNotMarkItSeen() {
        var layout = SplitLayout(pane: first)
        let click = SplitTap(layout)
        layout.reveal(second)
        #expect(!click.interacts(with: layout.focusedSplit))
    }
}
