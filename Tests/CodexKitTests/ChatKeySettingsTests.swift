import AgentKit
@testable import CodexKit
import Foundation
import KeymapKit
import Testing

@Suite struct CodexChatKeySettingsTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "codex-keys-\(UUID().uuidString)")
    private var settings: CodexChatKeySettings { CodexChatKeySettings(codexHome: home) }
    private let altK = [KeyChord(.character("k"), modifiers: .alt)]
    private let ctrlU = [KeyChord(.character("u"), modifiers: .ctrl)]

    private func edited(_ text: String, _ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> String {
        try CodexChatKeySettings.edited(text, bindings, path: "config.toml")
    }

    @Test func keySyntaxMapsBothWays() {
        #expect(CodexChatKeySettings.sequence("ctrl-x ctrl-s") == [
            KeyChord(.character("x"), modifiers: .ctrl), KeyChord(.character("s"), modifiers: .ctrl),
        ])
        #expect(CodexChatKeySettings.sequence("Shift-PageUp") == [KeyChord(.pageUp, modifiers: .shift)])
        #expect(CodexChatKeySettings.sequence("ctrl-minus") == [KeyChord(.character("-"), modifiers: .ctrl)])
        #expect(CodexChatKeySettings.sequence("leader c") == nil)
        #expect(CodexChatKeySettings.text(KeyChord(.pageDown, modifiers: [.alt, .ctrl])) == "ctrl-alt-page-down")
        #expect(CodexChatKeySettings.text(KeyChord(.character("k"), modifiers: .cmd)) == "super-k")
        #expect(!settings.canExpress([KeyChord(.character("a")), KeyChord(.character("b")), KeyChord(.character("c"))]))
    }

    @Test func missingConfigReadsTheDefaults() throws {
        let bindings = try settings.read()
        #expect(bindings[.halfPageUp] == [ctrlU])
        #expect(bindings[.lineUp] == [[KeyChord(.up)], [KeyChord(.character("k"))]])
        #expect(Set(bindings.keys) == Set(settings.actions))
    }

    @Test func writeAddsThePagerTableAndReadsItBack() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("model = \"gpt-5\"\n".utf8).write(to: settings.url)
        #expect(try settings.write([.lineUp: [altK], .halfPageUp: [ctrlU]]))
        #expect(try String(contentsOf: settings.url, encoding: .utf8) == """
        model = "gpt-5"

        [tui.keymap.pager]
        scroll_up = ["alt-k"]

        """)
        #expect(try settings.read()[.lineUp] == [altK])
        #expect(try !settings.write([.lineUp: [altK]]))
    }

    @Test func editReplacesValuesInPlaceAndAddsFieldsToTheTable() throws {
        let text = """
        [tui.keymap.pager]
        # Vim keys
        scroll_up = [
          "k",
          "up",
        ] # mine
        page_down = "space"

        [profiles.work]
        model = "o3"
        """
        #expect(try edited(text, [.lineUp: [altK], .bottom: [[KeyChord(.character("g"), modifiers: .shift)]], .pageDown: [[KeyChord(.space)]]]) == """
        [tui.keymap.pager]
        # Vim keys
        scroll_up = ["alt-k"] # mine
        page_down = "space"
        jump_bottom = ["shift-g"]

        [profiles.work]
        model = "o3"
        """)
    }

    @Test func emptyListUnbinds() throws {
        #expect(try edited("", [.pageUp: []]) == "[tui.keymap.pager]\npage_up = []\n")
        #expect(try edited("[tui.keymap.pager]\npage_up = []\n", [.pageUp: []]) == "[tui.keymap.pager]\npage_up = []\n")
    }

    @Test func formsThatCannotBeEditedAreRefused() throws {
        #expect(throws: AgentError.self) { try edited("[tui]\nkeymap = { pager = { page_up = \"k\" } }\n", [.pageUp: []]) }
        #expect(throws: AgentError.self) { try edited("[tui]\nkeymap.pager.page_up = \"k\"\n", [.pageDown: []]) }
        #expect(throws: AgentError.self) { try edited("[tui.keymap.pager]\npage_up = 3\n", [.pageDown: []]) }
        #expect(try edited("[tui]\nkeymap.pager.page_up = \"k\"\n", [.pageUp: []]) == "[tui]\nkeymap.pager.page_up = []\n")
    }
}
