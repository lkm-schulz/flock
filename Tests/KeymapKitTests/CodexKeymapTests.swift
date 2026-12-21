import Foundation
@testable import KeymapKit
import Testing
import TestSupport

private func keys(_ text: String) -> [KeyChord] {
    let sequence = text.split(separator: " ").compactMap { CodexKeymap.chord(String($0)) }
    precondition(sequence.count == text.split(separator: " ").count, "bad keys \(text)")
    return sequence
}

@Suite struct CodexKeymapTests {
    @Test func parsesCodexKeySyntax() {
        #expect(CodexKeymap.chord("ctrl-a") == KeyChord(.character("a"), modifiers: .ctrl))
        #expect(CodexKeymap.chord("Shift-Enter") == KeyChord(.enter, modifiers: .shift))
        #expect(CodexKeymap.chord("control-option-pgup") == KeyChord(.pageUp, modifiers: [.ctrl, .alt]))
        #expect(CodexKeymap.chord("cmd-k") == KeyChord(.character("k"), modifiers: .cmd))
        #expect(CodexKeymap.chord("super-k") == KeyChord(.character("k"), modifiers: .cmd))
        #expect(CodexKeymap.chord("f6") == KeyChord(.function(6)))
        #expect(CodexKeymap.chord("alt-,") == KeyChord(.character(","), modifiers: .alt))
        #expect(CodexKeymap.chord("ctrl-minus") == KeyChord(.character("-"), modifiers: .ctrl))
        #expect(CodexKeymap.chord("ж") == KeyChord(.character("ж")))
        for invalid in ["", "ctrl", "ctrl-ctrl-a", "a-ctrl", "f25", "hyper-a", "leader", "ctrl-ab"] {
            #expect(CodexKeymap.chord(invalid) == nil, "\(invalid)")
        }
        #expect(CodexKeymap.keyText(KeyChord(.pageDown, modifiers: [.alt, .ctrl])) == "ctrl-alt-page-down")
    }

    @Test func defaultsMatchCodex() {
        let keymap = CodexKeymap.defaults
        #expect(keymap.issues.isEmpty)
        #expect(keymap.leader == keys("ctrl-x"))
        #expect(keymap.sequences(context: "global", action: "open_external_editor") == [keys("ctrl-g")])
        #expect(keymap.sequences(context: "chat", action: "interrupt_turn") == [keys("esc")])
        #expect(keymap.sequences(context: "composer", action: "submit") == [keys("enter")])
        #expect(keymap.sequences(context: "editor", action: "move_up") == [keys("up"), keys("ctrl-p")])
        #expect(keymap.sequences(context: "editor", action: "insert_newline").contains(keys("shift-enter")))
        #expect(Set(keymap.bindings.map(\.context)) == Set(CodexKeymap.listedContexts))
        // Every default names a cataloged action.
        for binding in keymap.bindings {
            #expect(CodexKeymap.catalog.contains { $0.context == binding.context && $0.actions.contains(binding.action) })
        }
    }

    @Test func configuredActionsReplaceDefaults() {
        let keymap = CodexKeymap(configTOML: """
        model = "gpt-5"

        [tui.keymap.global]
        open_external_editor = ["f6", "ctrl-x ctrl-e"]
        open_transcript = []

        [tui.keymap.editor]
        move_up = "alt-k"
        """)
        #expect(keymap.issues.isEmpty)
        #expect(keymap.sequences(context: "global", action: "open_external_editor") == [keys("f6"), keys("ctrl-x ctrl-e")])
        #expect(keymap.sequences(context: "global", action: "open_transcript").isEmpty)
        #expect(keymap.sequences(context: "editor", action: "move_up") == [keys("alt-k")])
        #expect(keymap.sequences(context: "editor", action: "move_down") == [keys("down"), keys("ctrl-n")])
    }

    @Test func dottedAndInlineTablesParse() {
        let keymap = CodexKeymap(configTOML: """
        [tui]
        keymap = { global = { open_external_editor = "f6" } }
        """)
        #expect(keymap.sequences(context: "global", action: "open_external_editor") == [keys("f6")])
    }

    @Test func leaderBindingsExpandWithTheLeader() {
        let defaultLeader = CodexKeymap(configTOML: """
        [tui.keymap.global]
        open_external_editor = "leader e"
        """)
        #expect(defaultLeader.sequences(context: "global", action: "open_external_editor") == [keys("ctrl-x e")])

        let custom = CodexKeymap(configTOML: """
        [tui.keymap.global]
        leader = ["ctrl-q", "f12"]
        open_external_editor = "leader e"
        """)
        #expect(custom.sequences(context: "global", action: "open_external_editor") == [keys("ctrl-q e"), keys("f12 e")])

        let shadowed = CodexKeymap(configTOML: """
        [tui.keymap.global]
        copy = "ctrl-x"
        """)
        #expect(shadowed.leader.isEmpty)
    }

    @Test func composerFallsBackToGlobal() {
        let keymap = CodexKeymap(configTOML: """
        [tui.keymap.global]
        submit = "ctrl-enter"
        queue = "alt-enter"

        [tui.keymap.composer]
        queue = "ctrl-q"
        """)
        #expect(keymap.sequences(context: "composer", action: "submit") == [keys("ctrl-enter")])
        #expect(keymap.sequences(context: "composer", action: "queue") == [keys("ctrl-q")])
        #expect(keymap.sequences(context: "global", action: "submit").isEmpty)
    }

    @Test func brokenEntriesWarnAndKeepDefaults() {
        let keymap = CodexKeymap(configTOML: """
        [tui.keymap.global]
        open_external_editor = "hyper-g"
        open_transcript = 5
        no_such_action = "f1"

        [tui.keymap.nowhere]
        submit = "enter"

        [tui.keymap.pager]
        scroll_up = "a b c"
        """)
        #expect(keymap.error == nil)
        #expect(keymap.issues.map(\.message) == [
            "tui.keymap.global.no_such_action: unknown action",
            "tui.keymap.global.open_external_editor: unknown key \"hyper-g\"",
            "tui.keymap.global.open_transcript: expected a key or an array of keys",
            "tui.keymap.nowhere: unknown context",
            "tui.keymap.pager.scroll_up: \"a b c\": at most 2 strokes",
        ])
        #expect(keymap.sequences(context: "global", action: "open_external_editor") == [keys("ctrl-g")])
        #expect(keymap.sequences(context: "global", action: "open_transcript") == [keys("ctrl-t")])
    }

    @Test func reservedKeysAreDropped() {
        let keymap = CodexKeymap(configTOML: """
        [tui.keymap.global]
        copy = ["ctrl-c", "ctrl-shift-c"]

        [tui.keymap.chat]
        interrupt_turn = ["esc", "ctrl-k"]
        """)
        #expect(keymap.issues.map(\.message) == ["tui.keymap.global.copy: \"ctrl-c\" is reserved for fixed.interrupt_or_quit"])
        #expect(keymap.sequences(context: "global", action: "copy") == [keys("ctrl-shift-c")])
        #expect(keymap.sequences(context: "chat", action: "interrupt_turn") == [keys("esc"), keys("ctrl-k")])
    }

    @Test func conflictsWarnAndYieldingDefaultsGiveWay() {
        let conflict = CodexKeymap(configTOML: """
        [tui.keymap.global]
        copy = "ctrl-t"
        clear_terminal = "ctrl-g ctrl-g"
        """)
        #expect(conflict.issues.map(\.message) == [
            "tui.keymap.global.open_transcript: \"ctrl-t\" conflicts with \"ctrl-t\" of tui.keymap.global.copy",
            "tui.keymap.global.open_external_editor: \"ctrl-g\" conflicts with \"ctrl-g ctrl-g\" of tui.keymap.global.clear_terminal",
        ])
        // Both stay bound; routing decides.
        #expect(conflict.sequences(context: "global", action: "open_transcript") == [keys("ctrl-t")])

        let yielding = CodexKeymap(configTOML: """
        [tui.keymap.global]
        copy = "f8"
        """)
        #expect(yielding.issues.isEmpty)
        #expect(yielding.sequences(context: "chat", action: "toggle_voice").isEmpty)
        #expect(yielding.sequences(context: "global", action: "copy") == [keys("f8")])
    }

    @Test func syntaxErrorKeepsFallback() {
        let good = CodexKeymap(configTOML: "[tui.keymap.global]\nopen_external_editor = \"f6\"\n")
        let broken = CodexKeymap(configTOML: "[tui.keymap.global\n", keepingOnSyntaxError: good)
        #expect(broken.bindings == good.bindings)
        #expect(broken.error != nil)
        #expect(broken.issues.count == 1)
    }
}

@Suite struct FileCodexKeymapSourceTests {
    @Test func followsFileAndKeepsLastValidOnSyntaxError() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "codex-keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "config.toml")
        let elements = Elements(FileCodexKeymapSource(configURL: url).keymaps())
        #expect(try await elements.next() == .defaults)

        try Data("[tui.keymap.global]\nopen_external_editor = \"f6\"\n".utf8).write(to: url, options: .atomic)
        let good = try #require(try await elements.next())
        #expect(good.sequences(context: "global", action: "open_external_editor") == [keys("f6")])

        try Data("[tui.keymap".utf8).write(to: url, options: .atomic)
        let broken = try #require(try await elements.next())
        #expect(broken.bindings == good.bindings)
        #expect(broken.error != nil)

        try FileManager.default.removeItem(at: url)
        #expect(try await elements.next() == .defaults)
    }
}
