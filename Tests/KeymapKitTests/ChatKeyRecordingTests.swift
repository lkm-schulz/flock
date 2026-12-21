import Foundation
import KeymapKit
import Testing

@Suite struct ChatKeyRecordingTests {
    private let altK = KeyChord(.character("k"), modifiers: .alt)
    private let altJ = KeyChord(.character("j"), modifiers: .alt)
    private let pageUp = KeyChord(.pageUp)

    @Test func escapeCancelsAndDeleteRemovesOnlyWithoutModifiers() {
        #expect(ChatKeyRecording.input(KeyChord(.esc)) == .cancel)
        #expect(ChatKeyRecording.input(KeyChord(.backspace)) == .remove)
        #expect(ChatKeyRecording.input(KeyChord(.delete)) == .remove)
        let ctrlBackspace = KeyChord(.backspace, modifiers: .ctrl)
        #expect(ChatKeyRecording.input(ctrlBackspace) == .chord(ctrlBackspace))
        #expect(ChatKeyRecording.input(altK) == .chord(altK))
    }

    @Test func refusesTextEditingAndCommandChords() {
        #expect(ChatKeyRecording.refusal(KeyChord(.character("a"))) == .editsText(KeyChord(.character("a"))))
        #expect(ChatKeyRecording.refusal(KeyChord(.character("a"), modifiers: .ctrl)) != nil)
        #expect(ChatKeyRecording.refusal(KeyChord(.character("k"), modifiers: .super)) == .command(KeyChord(.character("k"), modifiers: .cmd)))
        #expect(ChatKeyRecording.refusal(altK) == nil)
        #expect(ChatKeyRecording.refusal(KeyChord(.character("u"), modifiers: .ctrl)) == nil)
        #expect(throws: ChatKeyRecording.Refusal.editsText(KeyChord(.enter))) {
            try ChatKeymap.defaults.recording(KeyChord(.enter), for: .lineUp)
        }
    }

    @Test func recordingAppendsOrReplacesInPlaceAndKeepsOtherActions() throws {
        let added = try ChatKeymap.defaults.recording(altK, for: .pageUp)
        #expect(added.sequences(for: .pageUp) == [[pageUp], [altK]])
        let replaced = try added.recording(altJ, for: .pageUp, replacing: [pageUp])
        #expect(replaced.sequences(for: .pageUp) == [[altJ], [altK]])
        let duplicate = try replaced.recording(altK, for: .pageUp, replacing: [altJ])
        #expect(duplicate.sequences(for: .pageUp) == [[altK]])
        for action in ChatKeyAction.allCases where action != .pageUp {
            #expect(duplicate.sequences(for: action) == ChatKeymap.defaults.sequences(for: action))
        }
    }

    @Test func removeAndRestoreDefault() throws {
        let removed = ChatKeymap.defaults.removing([pageUp], from: .pageUp)
        #expect(removed.sequences(for: .pageUp).isEmpty)
        #expect(!removed.isDefault(.pageUp))
        #expect(removed.isDefault(.pageDown))
        let restored = try removed.recording(altK, for: .lineUp).restoringDefault(for: .pageUp)
        #expect(restored.isDefault(.pageUp))
        #expect(restored.sequences(for: .lineUp) == [[altK]])
    }

    @Test func storeSavesEditedActionsAndKeepsOtherEntries() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "chat-keys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = #"{"bindings": {"chat:future": ["f9"], "scroll:lineUp": ["alt+k"], "scroll:top": ["ctrl+bogus", "ctrl+t"]}}"#
        try Data(original.utf8).write(to: url)
        let store = FileChatKeymapStore(url: url, pollInterval: .milliseconds(20))
        var states = store.states().makeAsyncIterator()
        let first = try #require(await states.next())
        try await store.save(try first.keymap.recording(altJ, for: .lineDown), actions: [.lineDown])
        let file = try JSONDecoder().decode(ChatKeymapFile.self, from: Data(contentsOf: url))
        #expect(file.bindings == [
            "chat:future": ["f9"], "scroll:lineUp": ["alt+k"], "scroll:top": ["ctrl+bogus", "ctrl+t"],
            "scroll:lineDown": ["alt+j"],
        ])
        let second = try #require(await states.next())
        #expect(second.keymap.sequences(for: .lineDown) == [[altJ]])
        #expect(second.keymap.sequences(for: .lineUp) == [[altK]])
    }

    @Test func storeWritesTheFullKeymapWithoutAReadableFile() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "chat-keys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FileChatKeymapStore(url: url)
        let edited = ChatKeymap.defaults.removing([pageUp], from: .pageUp)
        try await store.save(edited, actions: [.pageUp])
        let file = try JSONDecoder().decode(ChatKeymapFile.self, from: Data(contentsOf: url))
        #expect(ChatKeymap(file: file) == edited)
        #expect(file.bindings["scroll:pageUp"] == [])
    }
}
