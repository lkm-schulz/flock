import Foundation
import KeymapKit
import Testing

struct FlockShortcutStoreTests {
    @Test func carriesChatKeysForwardOnceAndReloadsOnlyFlockFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appending(path: "chat-keys.json")
        let data = Data(#"{"bindings":{"scroll:top":["ctrl+u"],"unknown":["f9"]}}"#.utf8)
        try data.write(to: original)
        let store = FlockShortcutStore(directory: directory)
        try store.prepare()
        var events = store.states().makeAsyncIterator()
        let first = try #require(await events.next())
        #expect(first.file.chat.sequences(for: .top) == [[KeyChord(.character("u"), modifiers: .ctrl)]])
        try await store.update {
            $0.window["split"] = ["cmd+g"]
            $0.setAgent("claude", action: "chat:modelPicker", keys: ["alt+k"])
        }
        try store.prepare()
        let edited = try #require(await events.next())
        #expect(edited.file.window["split"] == ["cmd+g"])
        #expect(edited.file.agents["claude"]?["chat:modelPicker"] == ["alt+k"])
        #expect(edited.file.bindings["unknown"] == ["f9"])
        #expect(try Data(contentsOf: original) == data)
        try Data("{".utf8).write(to: store.url, options: .atomic)
        let broken = try #require(await events.next())
        #expect(broken.error != nil)
        #expect(broken.file == edited.file)
        try Data(#"{"window":{"split":[]}}"#.utf8).write(to: store.url, options: .atomic)
        let external = try #require(await events.next())
        #expect(external.error == nil)
        #expect(external.file.window["split"] == [])
        #expect(external.file.chat == FlockShortcutFile().chat)
        try await store.update { $0 = FlockShortcutFile() }
        #expect(await events.next()?.file == FlockShortcutFile())
    }
}
