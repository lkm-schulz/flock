import KeymapKit
import ShellKit
import Testing

struct FlockWindowShortcutsTests {
    private func key(_ text: String) -> KeyChord { KeyChord(herdr: text)! }

    private func model(_ overrides: [String: [String]] = [:], enabled: Bool = true) -> FlockWindowShortcuts {
        FlockWindowShortcuts(keymap: .herdrDefaults, overrides: overrides, prefixEnabled: enabled)
    }

    private func route(_ keys: [String], in shortcuts: FlockWindowShortcuts) -> WindowKeyDispatcher<String>.Outcome {
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: .defaults)
        var result = WindowKeyDispatcher<String>.Outcome.passOn
        for text in keys {
            result = dispatcher.handle(key(text), textInputFocused: true, chatFocused: true)
        }
        return result
    }

    @Test func searchShortcutsRespectOverrides() {
        let bindings = model()
        #expect(route(["cmd+f"], in: bindings) == .window(.findInChat))
        #expect(route(["shift+cmd+f"], in: bindings) == .window(.searchMessages))
        #expect(route(["cmd+g"], in: bindings) == .window(.findNext))
        #expect(route(["shift+cmd+g"], in: bindings) == .window(.findPrevious))
        #expect(route(["cmd+g"], in: model(["find_next": []])) != .window(.findNext))
    }

    @Test func recentSessionKeysReachChatAndTerminalAndCanBeDisabled() {
        var dispatcher = WindowKeyDispatcher<String>(bindings: model().bindings, chat: .defaults)
        for chat in [true, false] {
            for (text, offset) in [("ctrl+tab", 1), ("ctrl+shift+tab", -1)] {
                #expect(dispatcher.handle(key(text), textInputFocused: chat, chatFocused: chat)
                    == .window(.cycleRecentSession(offset: offset)))
            }
        }
        #expect(route(["ctrl+tab"], in: model(["recent_session": []])) == .passOn)
    }

    @Test func holdingArchiveDoesNotArchiveTheNextSession() {
        for text in ["ctrl+shift+w", "shift+cmd+w"] {
            let shortcuts = model(["archive_session": [text]])
            var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: .defaults)
            #expect(dispatcher.handle(key(text), textInputFocused: true, chatFocused: true) == .window(.closePane))
            #expect(dispatcher.handle(key(text), textInputFocused: true, chatFocused: true, isRepeat: true) == .swallowed)
            #expect(dispatcher.handle(key("ctrl+tab"), textInputFocused: true, chatFocused: true, isRepeat: true)
                == .window(.cycleRecentSession(offset: 1)))
        }
    }

    @Test func closeAndArchiveShortcutsAreDistinct() {
        for enabled in [false, true] {
            let shortcuts = model(enabled: enabled)
            let commands: [String: ShellCommand] = [
                "cmd+w": .closeSplit, "shift+cmd+w": .closeWindow,
                "ctrl+shift+w": .closePane, "shift+cmd+t": .reopenSession,
            ]
            for (text, command) in commands {
                #expect(route([text], in: shortcuts) == .window(command))
                #expect(shortcuts.bindings.menuKeyEquivalent(for: command) == MacKeyEquivalent(key(text)))
            }
        }
        let edited = model(["archive_session": ["shift+cmd+w"]])
        #expect(edited.issues.isEmpty)
        #expect(route(["shift+cmd+w"], in: edited) == .window(.closePane))
        #expect(edited.bindings.menuKeyEquivalent(for: .closeWindow) == nil)
        #expect(edited.bindings.menuKeyEquivalent(for: .closePane) == MacKeyEquivalent(key("shift+cmd+w")))
    }

    @Test func navigationRespectsChatAndTerminalFocus() {
        let shortcuts = model()
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: FlockShortcutFile().chat)
        for text in ["ctrl+h", "ctrl+j", "ctrl+k", "ctrl+l", "ctrl+shift+j", "ctrl+shift+k"] {
            #expect(dispatcher.handle(key(text), textInputFocused: false, chatFocused: false) == .passOn)
        }
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .selectAgent(offset: 1)) == nil)
        for (text, action) in [("ctrl+j", ChatKeyAction.lineDown), ("ctrl+k", .lineUp),
                               ("ctrl+shift+j", .halfPageDown), ("ctrl+shift+k", .halfPageUp)] {
            let chord = key(text)
            #expect(dispatcher.handle(chord, textInputFocused: true, chatFocused: true) == .chat(action, sequence: [chord]))
        }
        for (letter, offset) in [("h", -1), ("l", 1)] {
            #expect(route(["ctrl+" + letter], in: shortcuts) == .window(.selectAgent(offset: offset)))
            #expect(route(["ctrl+shift+" + letter], in: shortcuts) == .window(.selectWorkspace(offset: offset)))
            #expect(route(["ctrl+cmd+" + letter], in: shortcuts) == .window(.selectTab(offset: offset)))
        }
        #expect(route(["ctrl+cmd+j"], in: shortcuts) == .window(.focusSplit(offset: -1)))
        #expect(route(["ctrl+cmd+k"], in: shortcuts) == .window(.focusSplit(offset: 1)))
    }

    @Test func directMovesRespectOverridesWithPrefixDisabled() {
        let shortcuts = model(enabled: false)
        for (letter, command) in [
            ("k", ShellCommand.moveTab(offset: -1)), ("j", .moveTab(offset: 1)),
            ("h", .moveWorkspace(offset: -1)), ("l", .moveWorkspace(offset: 1)),
        ] {
            let chord = "ctrl+alt+" + letter
            #expect(route([chord], in: shortcuts) == .window(command))
            #expect(shortcuts.bindings.menuKeyEquivalent(for: command) == MacKeyEquivalent(key(chord)))
        }
        let edited = model(["move_session_up": [], "new_session": ["ctrl+alt+h"]])
        #expect(edited.issues.isEmpty)
        #expect(route(["ctrl+alt+k"], in: edited) == .passOn)
        #expect(route(["ctrl+alt+h"], in: edited) == .window(.newTab))
        #expect(edited.bindings.menuKeyEquivalent(for: .moveWorkspace(offset: -1)) == nil)
    }

    @Test func menusUseOnlyThePrimaryDirectShortcut() {
        let overrides = [
            "prefix": ["ctrl+g"], "next_split": ["cmd+]", "ctrl+cmd+k", "prefix+l"],
            "previous_split": [], "rename_session": ["cmd+w", "prefix+r"],
        ]
        for enabled in [true, false] {
            let bindings = model(overrides, enabled: enabled).bindings
            #expect(bindings.menuKeyEquivalent(for: .openSettings)?.description == "⌘,")
            #expect(bindings.menuKeyEquivalent(for: .focusSplit(offset: 1))?.description == "⌘]")
            #expect(bindings.menuKeyEquivalent(for: .focusSplit(offset: -1)) == nil)
            #expect(bindings.menuKeyEquivalent(for: .renamePane) == nil)
            #expect(bindings.menuKeyEquivalent(for: .selectAgent(offset: 1)) == nil)
        }
    }

    @Test func workspaceAndSessionShortcutsRespectTerminalOverrides() {
        #expect(route(["shift+cmd+n"], in: model()) == .window(.newWorkspace))
        #expect(route(["ctrl+cmd+t"], in: model()) == .window(.openInTerminal))
        #expect(route(["shift+cmd+t"], in: model()) == .window(.reopenSession))
        let legacy = model(["open_in_terminal": ["shift+cmd+t"]])
        #expect(legacy.issues.isEmpty)
        #expect(route(["shift+cmd+t"], in: legacy) == .window(.openInTerminal))
        let edited = model(["open_in_terminal": ["cmd+g"]])
        #expect(route(["ctrl+cmd+t"], in: edited) == .passOn)
        #expect(route(["cmd+g"], in: edited) == .window(.openInTerminal))
    }

    @Test func nativeMenusAndAliases() {
        let shortcuts = model()
        #expect(shortcuts.issues.isEmpty)
        #expect(Set(shortcuts.rows.map(\.id)).count == shortcuts.rows.count)
        #expect(route(["ctrl+b", "shift+t"], in: shortcuts) == .window(.renamePane))
        #expect(route(["ctrl+b", "shift+p"], in: shortcuts) == .window(.renamePane))
        #expect(route(["ctrl+b", "x"], in: shortcuts) == .window(.closePane))
        #expect(route(["ctrl+b", "shift+x"], in: shortcuts) == .window(.closePane))
        #expect(route(["ctrl+b", "minus"], in: shortcuts) == .swallowed)
        #expect(route(["alt+cmd+t"], in: shortcuts) == .passOn)
        #expect(route(["cmd+9"], in: shortcuts) == .window(.selectWorkspaceIndex(9)))
        #expect(route(["ctrl+9"], in: shortcuts) == .window(.selectWorkspaceAgentIndex(9)))
        #expect(route(["ctrl+cmd+9"], in: shortcuts) == .window(.selectAgentIndex(9)))
        #expect(route(["ctrl+b", "9"], in: shortcuts) == .window(.selectTabIndex(9)))
        #expect(route(["cmd+comma"], in: shortcuts) == .window(.openSettings))
        #expect(route(["shift+cmd+c"], in: shortcuts) == .window(.copyPlainText))
        #expect(route(["ctrl+cmd+s"], in: shortcuts) == .window(.toggleSidebar))
    }

    @Test func customNumberBindingsTakePrecedenceOverNavigationDefaults() {
        let map = Keymap(configTOML: "[keys.indexed]\nagents = \"ctrl\"")
        let shortcuts = FlockWindowShortcuts(keymap: map, overrides: ["session_1": ["cmd+1"]], prefixEnabled: true)
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["cmd+1"], in: shortcuts) == .window(.selectTabIndex(1)))
        #expect(route(["cmd+2"], in: shortcuts) == .window(.selectWorkspaceIndex(2)))
        #expect(route(["ctrl+1"], in: shortcuts) == .window(.selectAgentIndex(1)))
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .selectWorkspaceAgentIndex(1)) == nil)
    }

    @Test func overridesReplaceAllAlternatesAndMenuKeys() {
        let shortcuts = model([
            "new_split": ["super+g", "ctrl+u", "prefix+y"], "new_session": [], "close_split": [],
            "settings": ["cmd+period"], "move_workspace_up": ["prefix+shift+j"],
        ])
        #expect(shortcuts.issues.isEmpty)
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .newSplit) == MacKeyEquivalent(key("cmd+g")))
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .newTab) == nil)
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .closeSplit) == nil)
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .openSettings) == MacKeyEquivalent(key("cmd+period")))
        for chord in ["cmd+backslash", "shift+cmd+backslash", "cmd+t", "cmd+w", "cmd+comma"] {
            #expect(route([chord], in: shortcuts) == .passOn)
        }
        #expect(route(["cmd+g"], in: shortcuts) == .window(.newSplit))
        #expect(route(["ctrl+u"], in: shortcuts) == .window(.newSplit))
        #expect(route(["ctrl+b", "y"], in: shortcuts) == .window(.newSplit))
        #expect(route(["ctrl+b", "shift+j"], in: shortcuts) == .window(.moveWorkspace(offset: -1)))
        #expect(route(["ctrl+b", "c"], in: shortcuts) == .swallowed)
    }

    @Test func prefixFollowsEditsWithoutDiscardingDisabledShortcuts() throws {
        let overrides = ["prefix": ["ctrl+g"], "new_split": ["prefix+plus", "cmd+period"]]
        let shortcuts = model(overrides)
        let disabled = model(overrides, enabled: false)
        #expect(shortcuts.rows == disabled.rows)
        let row = try #require(shortcuts.rows.first { $0.id == "new_split" })
        #expect(shortcuts.encoded(row.sequences, for: row) == overrides[row.id])
        #expect(shortcuts.refusal(key("a"), for: row) != nil)
        #expect(shortcuts.refusal(key("cmd+v"), for: row) != nil)
        #expect(shortcuts.refusal(key("ctrl+g"), for: row) == nil)
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: .defaults)
        #expect(dispatcher.handle(key("ctrl+g"), textInputFocused: true, chatFocused: true) == .swallowed)
        #expect(dispatcher.pendingPrefix == key("ctrl+g"))
        #expect(dispatcher.handle(key("plus"), textInputFocused: true, chatFocused: true) == .window(.newSplit))
        #expect(dispatcher.pendingPrefix == nil)
        #expect(route(["ctrl+g", "c"], in: shortcuts) == .window(.newTab))
        #expect(route(["ctrl+g"], in: disabled) == .passOn)
        #expect(route(["cmd+period"], in: disabled) == .window(.newSplit))
    }

    @Test func resetRestoresConfiguredAndMacKeys() throws {
        let map = Keymap(configTOML: "[keys]\nnew_tab = \"ctrl+g\"")
        let edited = FlockWindowShortcuts(keymap: map, overrides: ["new_session": ["cmd+g"]], prefixEnabled: true)
        let reset = FlockWindowShortcuts(keymap: map, overrides: [:], prefixEnabled: true)
        let row = try #require(edited.rows.first { $0.id == "new_session" })
        #expect(row.defaults == reset.rows.first { $0.id == row.id }?.sequences)
        #expect(route(["ctrl+g"], in: edited) == .passOn)
        #expect(route(["ctrl+g"], in: reset) == .window(.newTab))
        #expect(route(["cmd+t"], in: reset) == .window(.newTab))
        #expect(reset.bindings.menuKeyEquivalent(for: .newTab) == MacKeyEquivalent(key("ctrl+g")))
    }

    @Test func conflictsRemainEditableAndMenusOnlyShowReachableKeys() throws {
        let shortcuts = model(["new_session": ["cmd+w", "ctrl+b", "cmd+period"]])
        let row = try #require(shortcuts.rows.first { $0.id == "new_session" })
        #expect(row.sequences == [[key("cmd+w")], [key("ctrl+b")], [key("cmd+period")]])
        #expect(shortcuts.issues.count == 2)
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .newTab) == MacKeyEquivalent(key("cmd+period")))
        #expect(route(["cmd+w"], in: shortcuts) == .window(.closeSplit))
        #expect(route(["ctrl+b", "x"], in: shortcuts) == .window(.closePane))
    }

    @Test func externalEditsCannotCaptureTypingOrReservedKeys() throws {
        let shortcuts = model(["prefix": ["b"], "new_session": ["x", "cmd+q", "cmd+v", "cmd+g"], "copy_plain_text": ["cmd+y"]])
        let row = try #require(shortcuts.rows.first { $0.id == "new_session" })
        #expect(row.sequences.count == 4)
        #expect(shortcuts.issues.count == 4)
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .newTab) == MacKeyEquivalent(key("cmd+g")))
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .copyPlainText) == MacKeyEquivalent(key("cmd+y")))
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: .defaults)
        for chord in ["x", "b", "cmd+q", "cmd+v", "shift+cmd+c"] {
            #expect(dispatcher.handle(key(chord), textInputFocused: false, chatFocused: false) == .passOn)
        }
        #expect(route(["cmd+y"], in: shortcuts) == .window(.copyPlainText))
    }

    @Test func disablingConflictingConfigActionFreesChordForOtherAction() {
        let map = Keymap(configTOML: "[keys]\nnew_workspace = \"ctrl+g\"\nnew_tab = \"ctrl+g\"")
        let shortcuts = FlockWindowShortcuts(keymap: map, overrides: ["new_workspace": []], prefixEnabled: true)
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["ctrl+g"], in: shortcuts) == .window(.newTab))
    }

    @Test func duplicateOrInvalidOverridesKeepValidAlternates() throws {
        let shortcuts = model(["new_split": ["super+g", "cmd+g", "unknown", "prefix+y"]])
        let row = try #require(shortcuts.rows.first { $0.id == "new_split" })
        #expect(shortcuts.issues.count == 1)
        #expect(shortcuts.encoded(row.sequences, for: row) == ["cmd+g", "prefix+y"])
        #expect(route(["cmd+g"], in: shortcuts) == .window(.newSplit))
    }
}
