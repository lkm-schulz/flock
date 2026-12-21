import HerdrKit
@testable import HerdrViewUI
import Foundation
import ShellKit
import Testing

/// Command bar button of a split in the window toolbar (`WindowModel.toggleCommandBar(on:)`).
@MainActor struct WindowCommandBarTests {
    private let p1 = PaneID(rawValue: "w1:p1")
    private let p2 = PaneID(rawValue: "w1:p2")

    /// Two splits showing `p1` and `p2`, the right one focused.
    private func window() -> (WindowModel, left: Split.ID, right: Split.ID) {
        let model = WindowModel.restoredForTests()
        model.restoreLayout(SplitLayout(columns: [(pane: p1, mode: .chat), (pane: p2, mode: .chat)]))
        model.layout.focus(model.layout.splits[1].id)
        return (model, model.layout.splits[0].id, model.layout.splits[1].id)
    }

    @Test func buttonFocusesItsSplitAndOpensTheBarOverIt() {
        let (model, left, _) = window()
        model.toggleCommandBar(on: left)
        #expect(model.layout.focused == left)
        #expect(model.commandBar?.target == left)
        #expect(model.commandBar?.current == p1)
    }

    @Test func buttonOfAnotherSplitMovesTheOpenBarAndKeepsTheQuery() {
        let (model, left, right) = window()
        model.toggleCommandBar(on: right)
        model.setCommandBarQuery("ra")
        model.toggleCommandBar(on: left)
        #expect(model.layout.focused == left)
        #expect(model.commandBar?.target == left)
        #expect(model.commandBar?.query == "ra")
    }

    @Test func buttonOfTheTargetSplitClosesTheBar() {
        let (model, left, _) = window()
        model.toggleCommandBar(on: left)
        model.toggleCommandBar(on: left)
        #expect(model.commandBar == nil)
        #expect(model.layout.focused == left)
    }

    @Test func unknownSplitChangesNothing() {
        let (model, _, right) = window()
        model.toggleCommandBar(on: UUID())
        #expect(model.commandBar == nil)
        #expect(model.layout.focused == right)
    }
}
