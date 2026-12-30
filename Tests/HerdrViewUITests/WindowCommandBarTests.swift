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

    @Test func shortcutsSwitchAnOpenBarAndCloseTheirOwnMode() {
        let (model, _, _) = window()
        model.perform(.commandPalette)
        #expect(model.commandBar?.mode == .commands)
        model.perform(.quickSwitch)
        #expect(model.commandBar?.mode == .quickOpen)
        model.perform(.commandPalette)
        #expect(model.commandBar?.mode == .commands)
        model.perform(.commandPalette)
        #expect(model.commandBar == nil)
    }

    @Test func commandRunsInTheTargetSplitAfterTheBarCloses() throws {
        let (model, left, _) = window()
        model.perform(.commandPalette)
        let row = try #require(model.paletteCommands.first { $0.row.id == "previous_split" }?.row)
        model.pickCommandBarItem(.command(row), inNewSplit: false)
        #expect(model.commandBar == nil)
        #expect(model.layout.focused == left)
    }

    @Test func commandsOverANewEmptySplitKeepIt() throws {
        let (model, _, _) = window()
        model.perform(.newSplit)
        let target = try #require(model.commandBar?.target)
        model.perform(.commandPalette)
        let row = try #require(model.paletteCommands.first { $0.row.id == "toggle_sidebar" }?.row)
        model.pickCommandBarItem(.command(row), inNewSplit: false)
        #expect(model.layout.splits.count == 3)
        #expect(model.layout.focused == target)
    }

    @Test func navigationWithoutATargetIsUnavailable() throws {
        let model = WindowModel.restoredForTests()
        func reason(_ id: String) -> String? { model.paletteCommands.first { $0.row.id == id }?.row.unavailable }
        #expect(reason("next_split") == "Only one split")
        #expect(reason("zoom") == "Only one split")
        model.restoreLayout(SplitLayout(columns: [(pane: p1, mode: .chat), (pane: p2, mode: .chat)]))
        #expect(reason("next_split") == nil)
    }

    @Test func commandIDsAreUnique() {
        let ids = window().0.paletteCommands.map(\.row.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test func closeSplitOverANewEmptySplitClosesOnlyThatSplit() throws {
        let (model, left, right) = window()
        model.perform(.newSplit)
        try #require(model.commandBar?.purpose == .fillNewSplit)
        model.perform(.commandPalette)
        let row = try #require(model.paletteCommands.first { $0.row.id == "close_split" }?.row)
        model.pickCommandBarItem(.command(row), inNewSplit: false)
        #expect(model.layout.splits.map(\.id) == [left, right])
    }

    @Test func settingsPageOpensSettingsAtThatPage() throws {
        let (model, _, _) = window()
        var opened = false
        model.openSettings = { opened = true }
        model.perform(.commandPalette)
        let row = try #require(model.paletteCommands.first { $0.row.id == "settings.appearance" }?.row)
        model.pickCommandBarItem(.command(row), inNewSplit: false)
        #expect(opened)
        #expect(model.services.settingsTarget == SettingsTarget(tab: .appearance))
    }
}
