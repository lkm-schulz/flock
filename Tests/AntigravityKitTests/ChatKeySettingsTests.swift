import AgentKit
@testable import AntigravityKit
import Foundation
import KeymapKit
import Testing

@Suite struct AntigravityChatKeySettingsTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "agy-keys-\(UUID().uuidString)")
    private var settings: AntigravityChatKeySettings { AntigravityChatKeySettings(geminiHome: home) }
    private let ctrlHome = [KeyChord(.home, modifiers: .ctrl)]

    private func text() throws -> String { try String(contentsOf: settings.url, encoding: .utf8) }

    @Test func missingFileReadsTheDefaults() throws {
        let bindings = try settings.read()
        #expect(bindings[.pageUp] == [[KeyChord(.pageUp)]])
        #expect(bindings[.top] == [ctrlHome])
        #expect(bindings[.halfPageDown] == [[KeyChord(.down, modifiers: .shift)]])
        #expect(!settings.actions.contains(.lineUp))
    }

    @Test func writeChangesOnlyTheChangedActions() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: settings.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\n  \"cli.clear_screen\": [\"ctrl+l\"],\n  \"navigation.page_up\": [\"pgup\"]\n}\n".utf8).write(to: settings.url)
        #expect(try settings.write([
            .pageUp: [[KeyChord(.pageUp)]], .top: [], .pageDown: [[KeyChord(.pageDown, modifiers: .alt)]],
        ]))
        #expect(try text() == """
        {
          "cli.clear_screen": ["ctrl+l"],
          "navigation.page_up": ["pgup"],
          "navigation.go_to_top": [],
          "navigation.page_down": [
            "alt+pgdown"
          ]
        }

        """)
        let read = try settings.read()
        #expect(read[.top] == [])
        #expect(read[.pageDown] == [[KeyChord(.pageDown, modifiers: .alt)]])
    }

    @Test func keysOutsideTheTerminalVocabularyCannotBeExpressed() {
        #expect(!settings.canExpress([KeyChord(.character("k"), modifiers: .cmd)]))
        #expect(!settings.canExpress([KeyChord(.character("x"), modifiers: .ctrl), KeyChord(.character("k"))]))
        #expect(settings.canExpress(ctrlHome))
    }

    @Test func invalidFileIsRejected() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: settings.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: settings.url)
        #expect(throws: AgentError.self) { try settings.read() }
    }
}
