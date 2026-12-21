import Foundation
@testable import KeymapKit
import Testing
import TestSupport

private func chord(_ text: String) -> KeyChord {
    guard let chord = KeyChord(herdr: text) else { preconditionFailure("bad chord \(text)") }
    return chord
}

private func direct(_ text: String) -> KeyTrigger { .direct(chord(text)) }
private func prefixed(_ text: String) -> KeyTrigger { .afterPrefix(chord(text)) }

/// The `[keys]` part of a real user config, plus unrelated sections that must not disturb parsing.
private let userConfig = """
onboarding = false

[ui.sidebar.agents]
rows = [["state_icon", "workspace"], [{ token = "agent", bold = true }]]

[keys]
focus_agent = "alt+1..9"
previous_agent = "alt+h"
zoom = ["f9", "ctrl+shift+enter"]
split_horizontal = ["prefix+minus", "ctrl+shift+minus"]
new_tab = ["prefix+c", "ctrl+shift+t"]
previous_tab = ["prefix+p", "ctrl+shift+["]
next_tab = ["prefix+n", "ctrl+shift+]"]
previous_workspace = ["prefix+shift+k", "ctrl+shift+comma"]
switch_workspace = "prefix+shift+1..9"

[keys.indexed]
tabs = "ctrl+shift"

[theme]
name = "vesper"
"""

@Suite struct KeyChordTests {
    @Test func parsesHerdrChords() throws {
        let chord = try #require(KeyChord(herdr: "ctrl+shift+minus"))
        #expect(chord == KeyChord(.character("-"), modifiers: [.ctrl, .shift]))
        #expect(chord.description == "ctrl+shift+minus")
        #expect(KeyChord(herdr: "f9") == KeyChord(.function(9)))
        #expect(KeyChord(herdr: "hyper+x") == nil)
        #expect(KeyChord(herdr: "super+k")?.normalized == KeyChord(.character("k"), modifiers: .cmd))
    }

    @Test func configKeysRoundTrip() {
        for action in HerdrAction.simpleActions {
            #expect(HerdrAction(configKey: action.configKey) == action)
        }
        #expect(HerdrAction.reloadConfig.configKey == "reload_config")
        #expect(HerdrAction(configKey: "fullscreen") == .zoom)
        #expect(HerdrAction(configKey: "switch_tab", index: 3) == .switchTab(3))
    }
}

@Suite struct KeymapParsingTests {
    @Test func defaultsMatchHerdr() {
        let defaults = Keymap.herdrDefaults
        #expect(defaults.diagnostics.isEmpty)
        #expect(defaults.prefix == chord("ctrl+b"))
        #expect(defaults.bindings[.newTab] == [prefixed("c")])
        #expect(defaults.bindings[.help] == [prefixed("?")])
        #expect(defaults.bindings[.splitHorizontal] == [prefixed("minus")])
        #expect(defaults.bindings[.cyclePanePrevious] == [prefixed("shift+tab")])
        #expect(defaults.bindings[.remoteImagePaste] == [direct("ctrl+v")])
        #expect(defaults.bindings[.navigateWorkspaceUp] == [direct("up")])
        #expect(defaults.bindings[.switchTab(1)] == [prefixed("1")])
        #expect(defaults.bindings[.switchTab(9)] == [prefixed("9")])
        #expect(defaults.bindings[.openWorktree] == nil)
        #expect(defaults.bindings[.focusAgent(1)] == nil)
        #expect(defaults.commands.isEmpty)
    }

    @Test func userKeysReplaceDefaultsPerAction() {
        let keymap = Keymap(configTOML: userConfig)
        #expect(keymap.diagnostics.isEmpty)
        #expect(keymap.bindings[.zoom] == [direct("f9"), direct("ctrl+shift+enter")])
        #expect(keymap.bindings[.newTab] == [prefixed("c"), direct("ctrl+shift+t")])
        #expect(keymap.bindings[.nextTab] == [prefixed("n"), direct("ctrl+shift+]")])
        #expect(keymap.bindings[.previousWorkspace] == [prefixed("shift+k"), direct("ctrl+shift+comma")])
        #expect(keymap.bindings[.previousAgent] == [direct("alt+h")])
        // Untouched actions keep their defaults.
        #expect(keymap.bindings[.closePane] == [prefixed("x")])
        #expect(keymap.prefix == chord("ctrl+b"))
    }

    @Test func rangesExpandPerIndex() {
        let keymap = Keymap(configTOML: userConfig)
        #expect(keymap.bindings[.focusAgent(1)] == [direct("alt+1")])
        #expect(keymap.bindings[.focusAgent(9)] == [direct("alt+9")])
        #expect(keymap.bindings[.switchWorkspace(4)] == [prefixed("shift+4")])
        let partial = Keymap(configTOML: "[keys]\nswitch_tab = \"alt+2..4\"")
        #expect(partial.bindings[.switchTab(1)] == nil)
        #expect(partial.bindings[.switchTab(2)] == [direct("alt+2")])
        #expect(partial.bindings[.switchTab(4)] == [direct("alt+4")])
        #expect(partial.bindings[.switchTab(5)] == nil)
    }

    @Test func legacyIndexedAddsToFamily() {
        let keymap = Keymap(configTOML: userConfig)
        #expect(keymap.bindings[.switchTab(3)] == [prefixed("3"), direct("ctrl+shift+3")])
        let agents = Keymap(configTOML: "[keys]\nfocus_agent = \"alt+1..9\"\n[keys.indexed]\nagents = \"alt\"\nworkspaces = \"\"")
        #expect(agents.diagnostics.isEmpty)
        #expect(agents.bindings[.focusAgent(2)] == [direct("alt+2")])
        #expect(agents.bindings[.switchWorkspace(2)] == nil)
    }

    @Test func emptyStringUnbinds() {
        let keymap = Keymap(configTOML: "[keys]\nnew_tab = \"\"\nswitch_tab = \"\"\nclose_tab = [\"\", \"ctrl+shift+x\"]")
        #expect(keymap.diagnostics.isEmpty)
        #expect(keymap.bindings[.newTab] == nil)
        #expect(keymap.bindings[.switchTab(1)] == nil)
        #expect(keymap.bindings[.closeTab] == [direct("ctrl+shift+x")])
    }

    @Test func prefixAndAliasOverride() {
        let keymap = Keymap(configTOML: "[keys]\nprefix = \"ctrl+a\"\nfullscreen = \"f11\"")
        #expect(keymap.prefix == chord("ctrl+a"))
        #expect(keymap.bindings[.zoom] == [direct("f11")])
    }

    @Test func brokenEntriesKeepDefaultsWithDiagnostics() {
        let keymap = Keymap(configTOML: """
        [keys]
        new_tab = ["prefix+c", "ctrl+shfit+t"]
        close_tab = "alt+1..9"
        switch_tab = "prefix+1"
        frobnicate = "f1"
        detach = 3
        prefix = "nope+b"
        """)
        #expect(keymap.bindings[.newTab] == [prefixed("c")])
        #expect(keymap.bindings[.closeTab] == [prefixed("shift+x")])
        #expect(keymap.bindings[.switchTab(1)] == [prefixed("1")])
        #expect(keymap.bindings[.detach] == [prefixed("q")])
        #expect(keymap.prefix == chord("ctrl+b"))
        #expect(keymap.diagnostics.count == 6)
        #expect(keymap.diagnostics.contains { $0.hasPrefix("keys.frobnicate") })
    }

    @Test func syntaxErrorKeepsAllDefaults() {
        let keymap = Keymap(configTOML: "[keys\nnew_tab = \"ctrl+t\"")
        #expect(keymap.bindings == Keymap.herdrDefaults.bindings)
        #expect(keymap.issues.count == 1)
        #expect(keymap.error?.severity == .error)
    }

    @Test func syntaxErrorKeepsFallback() {
        let previous = Keymap(configTOML: "[keys]\nnew_tab = \"ctrl+t\"\nfrobnicate = \"f1\"")
        #expect(previous.error == nil && previous.issues.map(\.severity) == [.warning])
        let keymap = Keymap(configTOML: "[keys]\nnew_tab = ", keepingOnSyntaxError: previous)
        #expect(keymap.bindings == previous.bindings)
        #expect(keymap.issues.map(\.severity) == [.error])
        #expect(keymap.diagnostics.first?.hasPrefix("config.toml not applied") == true)
    }

    @Test func defaultsWarningComparesVersions() {
        let version = Keymap.defaultsHerdrVersion
        #expect(Keymap.defaultsWarning(installedHerdrVersion: version) == nil)
        #expect(Keymap.defaultsWarning(installedHerdrVersion: "herdr \(version)\n") == nil)
        #expect(Keymap.defaultsWarning(installedHerdrVersion: "v\(version)") == nil)
        let warning = Keymap.defaultsWarning(installedHerdrVersion: "herdr 99.0.0")
        #expect(warning?.severity == .warning)
        #expect(warning?.message.contains("99.0.0") == true)
    }

    /// Staleness signal for developers: fails after a Herdr upgrade until the defaults are regenerated.
    @Test(.enabled(if: installedHerdrVersion() != nil, "herdr not on PATH"))
    func defaultsMatchInstalledHerdr() throws {
        let installed = try #require(installedHerdrVersion())
        #expect(
            Keymap.defaultsWarning(installedHerdrVersion: installed) == nil,
            "installed \(installed), defaults from \(Keymap.defaultsHerdrVersion): run scripts/generate-keymap-defaults.sh"
        )
    }

    @Test func parsesCommands() {
        let keymap = Keymap(configTOML: """
        [[keys.command]]
        key = "prefix+alt+g"
        type = "popup"
        command = "lazygit"
        width = "80%"
        height = 30

        [[keys.command]]
        key = "ctrl+shift+g"
        command = "missing type"
        """)
        #expect(keymap.commands == [KeyCommand(
            trigger: prefixed("alt+g"), kind: .popup, command: "lazygit", width: .percent(80), height: .cells(30)
        )])
        #expect(keymap.diagnostics == ["keys.command[1]: missing type"])
    }
}

@Suite struct ShortcutPolicyTests {
    let keymap = Keymap(configTOML: userConfig)

    @Test func defaultPolicyKeepsLiteralChordsAndAddsMacConventions() {
        let table = ShortcutPolicy.default.shortcuts(for: keymap)
        let newTab = table.shortcuts(for: .action(.newTab))
        #expect(newTab.map(\.sequence) == [[chord("ctrl+b"), chord("c")], [chord("ctrl+shift+t")], [chord("cmd+t")]])
        #expect(newTab.map(\.origin) == [.herdr, .herdr, .macStandard])
        // The menu shows the chord from the Herdr config; the Mac convention stays active.
        #expect(table.menuKeyEquivalent(for: .action(.newTab))?.description == "⌃⇧T")
        #expect(table.menuKeyEquivalent(for: .action(.nextTab))?.description == "⌃⇧]")
        #expect(table.menuKeyEquivalent(for: .action(.previousTab))?.description == "⌃⇧[")
        #expect(table.menuKeyEquivalent(for: .action(.zoom))?.description == "F9")
        #expect(table.menuKeyEquivalent(for: .action(.help)) == nil)
        #expect(table.shortcuts(for: .action(.switchTab(2))).map(\.sequence).contains([chord("cmd+2")]))
    }

    @Test func appOwnsCommandW() {
        let table = ShortcutPolicy.default.shortcuts(for: keymap)
        #expect(table.shortcuts(for: .action(.closeTab)).map(\.origin) == [.herdr])
        #expect(!table.shortcuts.contains { $0.sequence == [chord("cmd+w")] })
    }

    @Test func excludesModeLocalActions() {
        let table = ShortcutPolicy.default.shortcuts(for: keymap)
        #expect(table.shortcuts(for: .action(.navigateWorkspaceUp)).isEmpty)
        #expect(table.shortcuts(for: .action(.remoteImagePaste)).isEmpty)
    }

    @Test func userChordWinsOverMacConvention() {
        let keymap = Keymap(configTOML: "[keys]\ngoto = \"cmd+t\"")
        let table = ShortcutPolicy.default.shortcuts(for: keymap)
        #expect(table.shortcuts(for: .action(.goto)).map(\.sequence).contains([chord("cmd+t")]))
        #expect(!table.shortcuts(for: .action(.newTab)).contains { $0.origin == .macStandard })
        #expect(table.conflicts.isEmpty)
    }

    @Test func herdrOnlyAddsNoMacChords() {
        let table = ShortcutPolicy.herdrOnly.shortcuts(for: keymap)
        #expect(!table.shortcuts.contains { $0.origin == .macStandard })
    }

    @Test func reportsConflicts() {
        let keymap = Keymap(configTOML: "[keys]\ngoto = \"ctrl+shift+t\"\nnew_tab = \"ctrl+shift+t\"\ndetach = \"ctrl+b\"")
        let table = ShortcutPolicy.herdrOnly.shortcuts(for: keymap)
        #expect(table.shortcuts(for: .action(.goto)).map(\.sequence) == [[chord("ctrl+shift+t")]])
        #expect(table.shortcuts(for: .action(.newTab)).isEmpty)
        #expect(table.shortcuts(for: .action(.detach)).isEmpty)
        #expect(table.conflicts.count == 2)
    }

    @Test func macKeyEquivalents() {
        let shift = MacKeyEquivalent(chord("ctrl+shift+t"))
        #expect(shift.character == "t")
        #expect(shift.modifiers == [.control, .shift])
        #expect(shift.description == "⌃⇧T")
        #expect(MacKeyEquivalent(chord("alt+super+left")).modifiers == [.option, .command])
        #expect(MacKeyEquivalent(chord("alt+super+left")).character == "\u{F702}")
        #expect(MacKeyEquivalent(chord("f9")).character == "\u{F70C}")
        #expect(MacKeyEquivalent(chord("ctrl+shift+enter")).description == "⌃⇧↩")
    }

    @Test func settingsDescriptionSpellsOutHardToReadKeys() {
        #expect(MacKeyEquivalent(chord("ctrl+pageup")).settingsDescription == "⌃Page Up")
        #expect(MacKeyEquivalent(chord("pagedown")).settingsDescription == "Page Down")
        #expect(MacKeyEquivalent(chord("home")).settingsDescription == "Home")
        #expect(MacKeyEquivalent(chord("alt+end")).settingsDescription == "⌥End")
        #expect(MacKeyEquivalent(chord("alt+shift+k")).settingsDescription == "⌥⇧K")
        #expect(MacKeyEquivalent(chord("ctrl+up")).settingsDescription == "⌃↑")
        #expect(MacKeyEquivalent(chord("ctrl+pageup")).description == "⌃⇞")
    }
}

@Suite struct KeyCodeTests {
    let shift = KeyChord.EventModifierMask.shift
    let control = KeyChord.EventModifierMask.control
    let command = KeyChord.EventModifierMask.command

    @Test func punctuationIgnoresShiftedCharacter() {
        #expect(KeyChord(keyCode: 33, modifierFlags: control | shift, charactersIgnoringModifiers: "{") == chord("ctrl+shift+["))
        #expect(KeyChord(keyCode: 30, modifierFlags: command | shift, charactersIgnoringModifiers: "}") == chord("cmd+shift+]"))
        #expect(KeyChord(keyCode: 18, modifierFlags: shift, charactersIgnoringModifiers: "!") == chord("shift+1"))
        #expect(KeyChord(keyCode: 27, modifierFlags: control | shift, charactersIgnoringModifiers: "_") == chord("ctrl+shift+minus"))
    }

    @Test func lettersFollowLayout() {
        #expect(KeyChord(keyCode: 17, modifierFlags: control | shift, charactersIgnoringModifiers: "T") == chord("ctrl+shift+t"))
        // QWERTZ: the physical US `y` key types `z`.
        #expect(KeyChord(keyCode: 16, modifierFlags: 0, charactersIgnoringModifiers: "z") == chord("z"))
    }

    /// German QWERTZ: umlauts sit on US punctuation keys, `+` and `#` are unshifted, shift+7 types `/`.
    @Test func qwertzKeysFollowLayout() {
        #expect(KeyChord(keyCode: 33, modifierFlags: 0, charactersIgnoringModifiers: "ü") == KeyChord(.character("ü")))
        #expect(KeyChord(keyCode: 33, modifierFlags: control | shift, charactersIgnoringModifiers: "Ü") == KeyChord(.character("ü"), modifiers: [.ctrl, .shift]))
        #expect(KeyChord(keyCode: 41, modifierFlags: control, charactersIgnoringModifiers: "ö") == KeyChord(.character("ö"), modifiers: .ctrl))
        #expect(KeyChord(keyCode: 27, modifierFlags: 0, charactersIgnoringModifiers: "ß") == KeyChord(.character("ß")))
        #expect(KeyChord(keyCode: 6, modifierFlags: control, charactersIgnoringModifiers: "y") == chord("ctrl+y"))
        #expect(KeyChord(keyCode: 30, modifierFlags: control, charactersIgnoringModifiers: "+") == chord("ctrl+plus"))
        #expect(KeyChord(keyCode: 44, modifierFlags: control, charactersIgnoringModifiers: "-") == chord("ctrl+minus"))
        #expect(KeyChord(keyCode: 26, modifierFlags: shift, charactersIgnoringModifiers: "/") == chord("shift+7"))
        #expect(KeyChord(keyCode: 18, modifierFlags: control, charactersIgnoringModifiers: "1") == chord("ctrl+1"))
    }

    /// French AZERTY: letters move, the digit row types symbols and accented letters without shift, digits with shift.
    @Test func azertyKeysFollowLayout() {
        #expect(KeyChord(keyCode: 12, modifierFlags: control, charactersIgnoringModifiers: "a") == chord("ctrl+a"))
        #expect(KeyChord(keyCode: 0, modifierFlags: 0, charactersIgnoringModifiers: "q") == chord("q"))
        #expect(KeyChord(keyCode: 19, modifierFlags: 0, charactersIgnoringModifiers: "é") == KeyChord(.character("é")))
        #expect(KeyChord(keyCode: 18, modifierFlags: 0, charactersIgnoringModifiers: "&") == chord("ampersand"))
        #expect(KeyChord(keyCode: 18, modifierFlags: shift, charactersIgnoringModifiers: "1") == chord("shift+1"))
    }

    @Test func specialKeysAndFallback() {
        #expect(KeyChord(keyCode: 36, modifierFlags: control | shift, charactersIgnoringModifiers: "\r") == chord("ctrl+shift+enter"))
        #expect(KeyChord(keyCode: 101, modifierFlags: 1 << 23, charactersIgnoringModifiers: "\u{F70C}") == chord("f9"))
        #expect(KeyChord(keyCode: 123, modifierFlags: 0, charactersIgnoringModifiers: "\u{F702}") == chord("left"))
        #expect(KeyChord(keyCode: 10, modifierFlags: 0, charactersIgnoringModifiers: "§") == KeyChord(.character("§")))
        #expect(KeyChord(keyCode: 56, modifierFlags: shift, charactersIgnoringModifiers: "") == nil)
    }

    @Test(arguments: ["esc", "enter", "ctrl+c", "shift+tab", "cmd+shift+[", "alt+up", "f12", "pagedown", "backspace", "ctrl+minus"])
    func keyEventReadsBackAsChord(_ text: String) throws {
        let event = try #require(chord(text).keyEvent)
        #expect(KeyChord(keyCode: event.keyCode, modifierFlags: event.modifierFlags, charactersIgnoringModifiers: event.characters) == chord(text))
    }

    @Test func keyEventCharacters() {
        #expect(chord("esc").keyEvent?.characters == "\u{1B}")
        #expect(chord("up").keyEvent?.characters == "\u{F700}")
        #expect(KeyChord(.character("ü")).keyEvent == nil)
    }

    @Test func matchesPolicyShortcuts() {
        var matcher = SequenceMatcher(ShortcutPolicy.default.shortcuts(for: Keymap(configTOML: userConfig)))
        let press = KeyChord(keyCode: 33, modifierFlags: control | shift, charactersIgnoringModifiers: "{")
        guard let press, case let .matched(shortcut) = matcher.handle(press) else {
            Issue.record("expected match")
            return
        }
        #expect(shortcut.target == .action(.previousTab))
    }
}

@Suite struct SequenceMatcherTests {
    let table = ShortcutPolicy.default.shortcuts(for: Keymap(configTOML: userConfig))

    @Test func prefixSequence() {
        var matcher = SequenceMatcher(table)
        #expect(matcher.handle(chord("ctrl+b")) == .pending)
        #expect(matcher.isPending)
        guard case let .matched(shortcut) = matcher.handle(chord("c")) else {
            Issue.record("expected match")
            return
        }
        #expect(shortcut.target == .action(.newTab))
        #expect(!matcher.isPending)
        #expect(matcher.handle(chord("c")) == .unmatched)
    }

    @Test func unboundKeyAfterPrefixCancels() {
        var matcher = SequenceMatcher(table)
        #expect(matcher.handle(chord("ctrl+b")) == .pending)
        #expect(matcher.handle(chord("y")) == .cancelled)
        #expect(matcher.handle(chord("esc")) == .unmatched)
    }

    @Test func directChords() {
        var matcher = SequenceMatcher(table)
        guard case let .matched(literal) = matcher.handle(chord("ctrl+shift+t")),
              case let .matched(mac) = matcher.handle(chord("super+t")) else {
            Issue.record("expected matches")
            return
        }
        #expect(literal.target == .action(.newTab))
        #expect(mac.target == .action(.newTab))
        #expect(matcher.handle(chord("ctrl+c")) == .unmatched)
    }

    @Test func resetLeavesPendingState() {
        var matcher = SequenceMatcher(table)
        _ = matcher.handle(chord("ctrl+b"))
        matcher.reset()
        #expect(matcher.handle(chord("c")) == .unmatched)
    }

    @Test func textInputKeepsTypingButNotPrefixOrCommands() {
        var matcher = SequenceMatcher(table)
        #expect(matcher.handle(chord("h"), textInputFocused: true) == .unmatched)
        // A bound option chord wins over the character it would type; an unbound one still types.
        guard case .matched = matcher.handle(chord("alt+h"), textInputFocused: true) else {
            Issue.record("expected bound option chord to match with text focus")
            return
        }
        #expect(matcher.handle(chord("alt+shift+7"), textInputFocused: true) == .unmatched)
        #expect(matcher.handle(chord("ctrl+b"), textInputFocused: true) == .pending)
        guard case let .matched(sequence) = matcher.handle(chord("c"), textInputFocused: true),
              case let .matched(command) = matcher.handle(chord("super+t"), textInputFocused: true),
              case let .matched(function) = matcher.handle(chord("f9"), textInputFocused: true) else {
            Issue.record("expected matches with text focus")
            return
        }
        #expect(sequence.target == .action(.newTab))
        #expect(command.target == .action(.newTab))
        #expect(function.target == .action(.zoom))
    }

    @Test func textInputPolicy() {
        for kept in ["a", "shift+a", "enter", "esc", "left", "cmd+v", "super+c", "cmd+shift+z", "cmd+shift+left", "cmd+backspace", "alt+left", "alt+shift+right", "alt+backspace"] {
            #expect(TextInputPolicy.textInputKeeps(chord(kept)), "\(kept)")
        }
        for shortcut in ["ctrl+b", "ctrl+shift+t", "cmd+t", "cmd+1", "cmd+shift+]", "f9", "alt+f2", "alt+h", "alt+1", "alt+shift+7", "alt+k"] {
            #expect(!TextInputPolicy.textInputKeeps(chord(shortcut)), "\(shortcut)")
        }
    }

    @Test func sequenceStartWinsOverSingleChord() {
        let shortcuts = [
            Shortcut(sequence: [chord("ctrl+b")], target: .action(.detach), origin: .herdr),
            Shortcut(sequence: [chord("ctrl+b"), chord("c")], target: .action(.newTab), origin: .herdr),
        ]
        var matcher = SequenceMatcher(shortcuts)
        #expect(matcher.handle(chord("ctrl+b")) == .pending)
    }
}

@Suite struct FileKeymapSourceTests {
    @Test func followsFileChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // The directory does not exist yet: the watcher follows its creation.
        let url = directory.appending(path: "herdr/config.toml")
        let stream = FileKeymapSource(configURL: url).keymaps()
        let elements = Elements(stream)
        #expect(try await elements.next() == .herdrDefaults)

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[keys]\nnew_tab = \"ctrl+t\"".utf8).write(to: url, options: .atomic)
        #expect(try await elements.next()?.bindings[.newTab] == [direct("ctrl+t")])

        // Atomic replace, as editors save.
        try Data("[keys]\nnew_tab = \"ctrl+y\"".utf8).write(to: url, options: .atomic)
        #expect(try await elements.next()?.bindings[.newTab] == [direct("ctrl+y")])

        // In-place write.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("[keys]\nnew_tab = \"ctrl+u\"".utf8))
        try handle.close()
        #expect(try await elements.next()?.bindings[.newTab] == [direct("ctrl+u")])

        try FileManager.default.removeItem(at: url)
        #expect(try await elements.next() == .herdrDefaults)
    }

    @Test func syntaxErrorKeepsLastGoodKeymap() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "config.toml")
        try Data("[keys\nnew_tab = \"ctrl+t\"".utf8).write(to: url, options: .atomic)
        let elements = Elements(FileKeymapSource(configURL: url).keymaps())
        let initial = try #require(try await elements.next())
        #expect(initial.bindings == Keymap.herdrDefaults.bindings)
        #expect(initial.diagnostics.count == 1)

        try Data("[keys]\nnew_tab = \"ctrl+t\"".utf8).write(to: url, options: .atomic)
        let good = try #require(try await elements.next())
        #expect(good.bindings[.newTab] == [direct("ctrl+t")])
        #expect(good.diagnostics.isEmpty)

        try Data("[keys]\nnew_tab = \"ctrl+y".utf8).write(to: url, options: .atomic)
        let broken = try #require(try await elements.next())
        #expect(broken.bindings == good.bindings)
        #expect(broken.diagnostics.count == 1)
    }

    @Test func staleDefaultsWarnOnEveryElement() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "config.toml")
        let elements = Elements(FileKeymapSource(configURL: url, installedHerdrVersion: "herdr 99.0.0").keymaps())
        let keymap = try #require(try await elements.next())
        #expect(keymap.bindings == Keymap.herdrDefaults.bindings)
        #expect(keymap.issues.map(\.severity) == [.warning])
    }

    @Test func unreadableConfigFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "config.toml")
        try Data("[keys]".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        let elements = Elements(FileKeymapSource(configURL: url).keymaps())
        await #expect(throws: KeymapError.self) { _ = try await elements.next() }
    }

    @Test func fakeSourceStreamsUpdates() async throws {
        let source = FakeKeymapSource()
        var iterator = source.keymaps().makeAsyncIterator()
        #expect(try await iterator.next()?.prefix == KeyChord(.character("b"), modifiers: .ctrl))
        let next = Keymap(prefix: KeyChord(.character("a"), modifiers: .ctrl), bindings: [.newTab: [.afterPrefix(KeyChord(.character("c")))]])
        source.send(next)
        let received = try await iterator.next()
        #expect(received == next)
        #expect(received?.action(for: .afterPrefix(KeyChord(.character("c")))) == .newTab)
    }
}

/// `herdr --version` output of the `herdr` on PATH, nil when none runs.
private func installedHerdrVersion() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["herdr", "--version"]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self)
}

struct Timeout: Error {}

/// Reads a stream element by element; `next` fails after a deadline, so a missed file event fails the test instead
/// of hanging it. Used by one test task at a time.
final class Elements<Value: Sendable>: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<Value, Error>.Iterator

    init(_ stream: AsyncThrowingStream<Value, Error>) { iterator = stream.makeAsyncIterator() }

    func next(seconds: Double = 3) async throws -> Value? {
        try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await self.iterator.next() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }
}
