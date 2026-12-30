import Foundation
import KeymapKit
import Testing

@Suite struct ChatKeymapTests {
    private let pageUp = [KeyChord(.pageUp)]
    private let altK = [KeyChord(.character("k"), modifiers: .alt)]

    @Test func omittedActionsKeepDefaultsAndEmptyListUnbinds() {
        let keymap = ChatKeymap(file: ChatKeymapFile(bindings: ["scroll:lineUp": ["alt+k"], "scroll:pageUp": []]))
        #expect(keymap.sequences(for: .lineUp) == [altK])
        #expect(keymap.sequences(for: .pageUp).isEmpty)
        #expect(keymap.sequences(for: .bottom) == ChatKeymap.defaults.sequences(for: .bottom))
        #expect(keymap.issues.isEmpty)
    }

    @Test func unknownEntriesAreSkippedWithWarnings() {
        let keymap = ChatKeymap(file: ChatKeymapFile(bindings: ["chat:nope": ["a"], "scroll:top": ["ctrl+bogus", "ctrl+t"]]))
        #expect(keymap.sequences(for: .top) == [[KeyChord(.character("t"), modifiers: .ctrl)]])
        #expect(keymap.issues.count == 2)
        #expect(keymap.issues.allSatisfy { $0.severity == .warning })
    }

    @Test func sharedSequenceStaysWithTheFirstAction() {
        let keymap = ChatKeymap(file: ChatKeymapFile(bindings: ["scroll:lineUp": ["pageup"]]))
        #expect(keymap.routing.first { $0.sequence == pageUp }?.target == .lineUp)
        #expect(keymap.sequences(for: .pageUp) == [pageUp])
    }

    @Test func fileRoundTrips() throws {
        var keymap = ChatKeymap.defaults
        keymap.set([altK, [KeyChord(.character("x"), modifiers: .ctrl), KeyChord(.character("k"))]], for: .lineUp)
        let data = try JSONEncoder().encode(keymap.file)
        #expect(ChatKeymap(file: try JSONDecoder().decode(ChatKeymapFile.self, from: data)) == keymap)
    }

    @Test func storeReportsMalformedFileAndKeepsLastKeymap() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "chat-keys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{\"bindings\": {\"scroll:lineUp\": [\"alt+k\"]}}".utf8).write(to: url)
        let store = FileChatKeymapStore(url: url, pollInterval: .milliseconds(20))
        var states = store.states().makeAsyncIterator()
        let first = try #require(await states.next())
        #expect(first.keymap.sequences(for: .lineUp) == [altK])
        #expect(first.error == nil)
        try Data("{".utf8).write(to: url)
        let second = try #require(await states.next())
        #expect(second.error != nil)
        #expect(second.keymap == first.keymap)
    }
}
