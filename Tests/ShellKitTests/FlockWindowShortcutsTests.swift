import Foundation
import KeymapKit
import ShellKit
import Testing

struct FlockWindowShortcutsTests {
    private func key(_ text: String) -> KeyChord { KeyChord(herdr: text)! }

    private func model(_ overrides: [String: [String]] = [:], enabled: Bool = true) -> FlockWindowShortcuts {
        FlockWindowShortcuts(overrides: overrides, prefixEnabled: enabled)
    }

    private func route(_ keys: [String], in shortcuts: FlockWindowShortcuts) -> WindowKeyDispatcher<String>.Outcome {
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: .defaults)
        var result = WindowKeyDispatcher<String>.Outcome.passOn
        for text in keys {
            result = dispatcher.handle(key(text), textInputFocused: true, chatFocused: true)
        }
        return result
    }

    @Test func resolvedBindingsFollowPrefixModeAndOverrides() {
        let overrides = ["rename_session": ["prefix+r"]]
        let cached = WindowBindings(overrides: overrides)
        for enabled in [true, false, true] {
            #expect(cached.bindings(prefixEnabled: enabled) == model(overrides, enabled: enabled).bindings)
        }
        #expect(cached.bindings(prefixEnabled: true) != cached.bindings(prefixEnabled: false))
    }

    @Test func sessionShortcutsRespectOverrides() {
        let defaults = model()
        for (keyName, command, id) in [
            ("cmd+r", ShellCommand.renamePane, "rename_session"),
            ("ctrl+shift+r", .generateSessionTitle, "generate_session_title"),
            ("ctrl+shift+i", .copySessionID, "copy_session_id"),
        ] {
            #expect(route([keyName], in: defaults) == .window(command))
            #expect(defaults.bindings.menuKeyEquivalent(for: command) == MacKeyEquivalent(key(keyName)))
            #expect(route([keyName], in: model([id: []])) != .window(command))
        }
        #expect(route(["ctrl+r"], in: defaults) != .window(.renamePane))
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

    @Test func controlEnterSendsNowOnlyInChat() throws {
        let chord = try #require(KeyChord(keyCode: 36, modifierFlags: KeyChord.EventModifierMask.control,
                                         charactersIgnoringModifiers: "\r"))
        for enabled in [false, true] {
            var dispatcher = WindowKeyDispatcher<String>(bindings: model(enabled: enabled).bindings, chat: FlockShortcutFile().chat)
            #expect(dispatcher.handle(chord, textInputFocused: true, chatFocused: true) == .chat(.sendNow, sequence: [chord]))
            #expect(dispatcher.handle(chord, textInputFocused: true, chatFocused: false) == .passOn)
        }
    }

    @Test func navigationRespectsChatAndTerminalFocus() {
        let shortcuts = model()
        var dispatcher = WindowKeyDispatcher<String>(bindings: shortcuts.bindings, chat: FlockShortcutFile().chat)
        for text in ["ctrl+h", "ctrl+j", "ctrl+k", "ctrl+l", "ctrl+shift+j", "ctrl+shift+k"] {
            #expect(dispatcher.handle(key(text), textInputFocused: false, chatFocused: false) == .passOn)
        }
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .cycleSession(.sessions, offset: 1)) == nil)
        for (text, action) in [("ctrl+j", ChatKeyAction.lineDown), ("ctrl+k", .lineUp),
                               ("ctrl+shift+j", .halfPageDown), ("ctrl+shift+k", .halfPageUp)] {
            let chord = key(text)
            #expect(dispatcher.handle(chord, textInputFocused: true, chatFocused: true) == .chat(action, sequence: [chord]))
        }
        for (letter, offset) in [("h", -1), ("l", 1)] {
            #expect(route(["ctrl+" + letter], in: shortcuts) == .window(.cycleSession(.sessions, offset: offset)))
            #expect(route(["ctrl+shift+" + letter], in: shortcuts) == .window(.focusSplit(offset: offset)))
            #expect(route(["ctrl+cmd+" + letter], in: shortcuts) == .window(.cycleSession(.workspaceSessions, offset: offset)))
        }
        for modifier in ["ctrl", "cmd"] {
            #expect(route([modifier + "+["], in: shortcuts) == .window(.focusSplit(offset: -1)))
            #expect(route([modifier + "+]"], in: shortcuts) == .window(.focusSplit(offset: 1)))
        }
        #expect(route(["ctrl+cmd+j"], in: shortcuts) == .window(.selectWorkspace(offset: 1)))
        #expect(route(["ctrl+cmd+k"], in: shortcuts) == .window(.selectWorkspace(offset: -1)))
    }

    @Test func independentAgentBindingsKeepBothSessionCycles() {
        let shortcuts = model([
            "next_global_agent": ["ctrl+alt+1"], "previous_global_agent": ["ctrl+alt+2"],
            "next_workspace_agent": ["ctrl+alt+3"], "previous_workspace_agent": ["ctrl+alt+4"],
        ], enabled: false)
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["ctrl+alt+1"], in: shortcuts) == .window(.cycleSession(.agents, offset: 1)))
        #expect(route(["ctrl+alt+2"], in: shortcuts) == .window(.cycleSession(.agents, offset: -1)))
        #expect(route(["ctrl+alt+3"], in: shortcuts) == .window(.cycleSession(.workspaceAgents, offset: 1)))
        #expect(route(["ctrl+alt+4"], in: shortcuts) == .window(.cycleSession(.workspaceAgents, offset: -1)))
        #expect(route(["ctrl+l"], in: shortcuts) == .window(.cycleSession(.sessions, offset: 1)))
        #expect(route(["ctrl+cmd+h"], in: shortcuts) == .window(.cycleSession(.workspaceSessions, offset: -1)))
    }

    @Test func storedCycleDefaultsFollowSessionsAndCustomKeysStayOnAgents() throws {
        let json = #"{"window":{"next_agent":["ctrl+l"],"previous_agent":["ctrl+alt+1"]}}"#
        let file = try JSONDecoder().decode(FlockShortcutFile.self, from: Data(json.utf8))
        let shortcuts = model(file.window)
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["ctrl+l"], in: shortcuts) == .window(.cycleSession(.sessions, offset: 1)))
        #expect(route(["ctrl+alt+1"], in: shortcuts) == .window(.cycleSession(.agents, offset: -1)))
        #expect(try JSONDecoder().decode(FlockShortcutFile.self, from: JSONEncoder().encode(file)) == file)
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
            #expect(bindings.menuKeyEquivalent(for: .cycleSession(.sessions, offset: 1)) == nil)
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
        for i in 1...9 {
            #expect(route(["ctrl+\(i)"], in: shortcuts) == .window(.selectSessionIndex(.sessions, i)))
            #expect(route(["ctrl+cmd+\(i)"], in: shortcuts) == .window(.selectSessionIndex(.workspaceSessions, i)))
            #expect(route(["ctrl+b", "\(i)"], in: shortcuts) == .window(.selectSessionIndex(.workspaceSessions, i)))
            #expect(shortcuts.bindings.menuKeyEquivalent(for: .selectSessionIndex(.agents, i)) == nil)
            #expect(shortcuts.bindings.menuKeyEquivalent(for: .selectSessionIndex(.workspaceAgents, i)) == nil)
        }
        #expect(route(["cmd+comma"], in: shortcuts) == .window(.openSettings))
        #expect(route(["shift+cmd+c"], in: shortcuts) == .window(.copyPlainText))
        #expect(route(["ctrl+cmd+s"], in: shortcuts) == .window(.toggleSidebar))
        for chord in ["cmd+plus", "cmd+=", "shift+cmd+="] {
            #expect(route([chord], in: shortcuts) == .window(.resizeFonts(by: 1)))
        }
        #expect(route(["cmd+minus"], in: shortcuts) == .window(.resizeFonts(by: -1)))
        #expect(route(["cmd+0"], in: shortcuts) == .window(.resetFontSizes))
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .resizeFonts(by: 1)) == MacKeyEquivalent(key("cmd+plus")))
        #expect(route(["ctrl+cmd+e"], in: shortcuts) == .window(.toggleWorkspaceCollapse))
        #expect(route(["ctrl+shift+cmd+e"], in: shortcuts) == .window(.toggleAllWorkspacesCollapse))
    }

    @Test func legacyNumbersAdoptSessionDefaultsAndPreserveCustomBindings() throws {
        let json = #"""
        {"window":{"session_1":["prefix+1","ctrl+1"],"agent_1":["ctrl+cmd+1"],"session_2":[],"agent_2":["ctrl+alt+2"]}}
        """#
        let file = try JSONDecoder().decode(FlockShortcutFile.self, from: Data(json.utf8))
        let shortcuts = model(file.window, enabled: false)
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["ctrl+1"], in: shortcuts) == .window(.selectSessionIndex(.sessions, 1)))
        #expect(route(["ctrl+cmd+1"], in: shortcuts) == .window(.selectSessionIndex(.workspaceSessions, 1)))
        #expect(route(["ctrl+cmd+2"], in: shortcuts) == .passOn)
        #expect(route(["ctrl+alt+2"], in: shortcuts) == .window(.selectSessionIndex(.agents, 2)))
        #expect(try JSONDecoder().decode(FlockShortcutFile.self, from: JSONEncoder().encode(file)) == file)
    }

    @Test func customNumberBindingsTakePrecedenceOverNavigationDefaults() {
        let shortcuts = model(["workspace_agent_1": ["cmd+1"], "global_agent_1": ["ctrl+1"]])
        #expect(shortcuts.issues.isEmpty)
        #expect(route(["cmd+1"], in: shortcuts) == .window(.selectSessionIndex(.workspaceAgents, 1)))
        #expect(route(["cmd+2"], in: shortcuts) == .window(.selectWorkspaceIndex(2)))
        #expect(route(["ctrl+1"], in: shortcuts) == .window(.selectSessionIndex(.agents, 1)))
        #expect(shortcuts.bindings.menuKeyEquivalent(for: .selectSessionIndex(.sessions, 1)) == nil)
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

    @Test func resetRestoresPrefixAndMacKeys() throws {
        let edited = model(["new_session": ["cmd+g"]])
        let reset = model()
        let row = try #require(edited.rows.first { $0.id == "new_session" })
        #expect(row.defaults == reset.rows.first { $0.id == row.id }?.sequences)
        #expect(route(["ctrl+b", "c"], in: edited) == .swallowed)
        #expect(route(["ctrl+b", "c"], in: reset) == .window(.newTab))
        #expect(route(["cmd+t"], in: reset) == .window(.newTab))
        #expect(reset.bindings.menuKeyEquivalent(for: .newTab) == MacKeyEquivalent(key("cmd+t")))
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

    @Test func disabledActionLeavesChordAvailable() {
        let shortcuts = model(["new_workspace": [], "new_session": ["ctrl+g"]])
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

    @Test func herdrImportCarriesChangedActionsOnly() throws {
        let herdr = Keymap(configTOML: """
            [keys]
            prefix = "ctrl+a"
            next_tab = ["prefix+n", "ctrl+shift+]"]
            focus_pane_down = "ctrl+shift+j"
            focus_pane_right = "ctrl+shift+l"
            """)
        let entries = FlockWindowShortcuts.entries(importing: herdr)
        #expect(entries["prefix"] == ["ctrl+a"])
        #expect(entries["next_session"]?.prefix(2) == ["prefix+n", "ctrl+shift+]"])
        let split = try #require(entries["next_split"])
        #expect(split.contains("ctrl+shift+l") && split.contains("cmd+]"))
        #expect(!split.contains("ctrl+shift+j"))
        #expect(entries["new_workspace"] == nil)
        #expect(FlockWindowShortcuts.entries(importing: .herdrDefaults).isEmpty)
        let shortcuts = model(entries, enabled: true)
        #expect(route(["ctrl+a", "n"], in: shortcuts) == .window(.cycleSession(.workspaceSessions, offset: 1)))
    }

    @Test func commandPaletteYieldsItsChordToStoredShortcuts() {
        let chord = KeyChord(.character("p"), modifiers: [.cmd, .shift])
        let defaults = FlockWindowShortcuts(overrides: [:], prefixEnabled: false).bindings
        #expect(defaults.menuKeyEquivalent(for: .commandPalette) == MacKeyEquivalent(chord))
        let stored = FlockWindowShortcuts(overrides: ["workspace_1": ["cmd+shift+p"]], prefixEnabled: false)
        #expect(stored.bindings.menuKeyEquivalent(for: .selectWorkspaceIndex(1)) == MacKeyEquivalent(chord))
        #expect(stored.bindings.menuKeyEquivalent(for: .commandPalette) == nil)
        #expect(stored.issues.isEmpty)
    }
}
