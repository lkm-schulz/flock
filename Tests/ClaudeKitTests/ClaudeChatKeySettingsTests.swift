import AgentKit
import ClaudeKit
import Foundation
import KeymapKit
import Testing

@Suite struct ClaudeChatKeySettingsTests {
    private let url = FileManager.default.temporaryDirectory.appending(path: "claude-keys-\(UUID().uuidString)/keybindings.json")
    private var settings: ClaudeChatKeySettings { ClaudeChatKeySettings(url: url) }
    private let altK = [KeyChord(.character("k"), modifiers: .alt)]
    private let pageUp = [KeyChord(.pageUp)]

    private func text() throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func missingFileReadsTheDefaults() throws {
        let bindings = try settings.read()
        #expect(bindings[.pageUp] == [pageUp])
        #expect(bindings[.lineUp] == [])
        #expect(Set(bindings.keys) == Set(settings.actions))
        #expect(!settings.actions.contains(.interrupt))
    }

    @Test func writeCreatesAScrollBlockAndUnbindsWithNull() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(try settings.write([.lineUp: [altK], .pageUp: []]))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text().utf8)) as? [String: Any])
        let blocks = try #require(object["bindings"] as? [[String: Any]])
        #expect(blocks.count == 1)
        #expect(blocks[0]["context"] as? String == "Scroll")
        let entries = try #require(blocks[0]["bindings"] as? [String: Any])
        #expect(entries["alt+k"] as? String == "scroll:lineUp")
        #expect(entries["pageup"] is NSNull)
        let read = try settings.read()
        #expect(read[.lineUp] == [altK])
        #expect(read[.pageUp] == [])
        #expect(try !settings.write([.lineUp: [altK], .pageUp: []]))
    }

    @Test func writeEditsTheBlockThatBindsTheKeyAndKeepsFormatting() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = """
        {
          "$schema": "https://www.schemastore.org/claude-code-keybindings.json",
          "bindings": [
            { "context": "Scroll", "bindings": { "PageUp": "scroll:pageUp", "alt+j": "scroll:lineDown" } },
            {
              "context": "Chat",
              "bindings": {
                "ctrl+e": "chat:externalEditor"
              }
            }
          ]
        }

        """
        try write(original)
        try settings.write([.pageUp: [pageUp, [KeyChord(.character("b"), modifiers: .ctrl)]], .lineDown: []])
        let edited = try text()
        #expect(edited.contains("\"PageUp\": \"scroll:pageUp\""))
        #expect(edited.contains("\"alt+j\": null"))
        #expect(edited.contains("\"ctrl+b\": \"scroll:pageUp\""))
        #expect(edited.contains("""
            {
              "context": "Chat",
              "bindings": {
                "ctrl+e": "chat:externalEditor"
              }
            }
        """))
        let read = try settings.read()
        #expect(read[.pageUp] == [pageUp, [KeyChord(.character("b"), modifiers: .ctrl)]])
        #expect(read[.lineDown] == [])
    }

    @Test func invalidFileIsRejected() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try write("{ nope")
        #expect(throws: AgentError.self) { try settings.read() }
        #expect(throws: AgentError.self) { try settings.write([.lineUp: [altK]]) }
        #expect(try text() == "{ nope")
    }

    @Test func reservedKeysCannotBeExpressed() {
        #expect(!settings.canExpress([KeyChord(.character("c"), modifiers: .ctrl)]))
        #expect(settings.canExpress([KeyChord(.character("x"), modifiers: .ctrl), KeyChord(.character("c"), modifiers: .ctrl)]))
    }
}
