import AgentKit
import ClaudeKit
import Foundation
@testable import FlockUI
import KeymapKit
import ShellKit
import Testing

struct FlockShortcutsTests {
    @MainActor @Test func windowBindingsFollowLiveOverridesAndReset() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FlockShortcutStore(directory: directory)
        try store.prepare()
        let services = WindowModel.restoredForTests().services
        services.makeSessionWindow = { fatalError("Unexpected window creation") }
        services.flockShortcuts = FlockShortcuts(
            store: store, agent: { FlockAgentShortcuts(kind: $0, overrides: $1) }, importClaude: { [:] }
        )
        let reader = Task { await services.runChatKeymap() }
        defer { reader.cancel() }

        func check(_ overrides: [String: [String]]) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while services.windowShortcuts != overrides && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(services.windowShortcuts == overrides)
            for enabled in [true, false] {
                let expected = FlockWindowShortcuts(overrides: overrides, prefixEnabled: enabled)
                #expect(services.shellBindings(prefixEnabled: enabled) == expected.bindings)
            }
        }

        try await check([:])
        let changed = ["rename_session": ["prefix+r"]]
        try await store.update { $0.window = changed }
        try await check(changed)
        try await store.update { $0.window = [:] }
        try await check([:])
    }

    @Test func importCopiesBothScopesAndNeverWritesBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FlockShortcutStore(directory: directory)
        try store.prepare()
        let source = directory.appending(path: "keybindings.json")
        let settings = ClaudeChatKeySettings(url: source)
        let shortcuts = FlockShortcuts(
            store: store, agent: { FlockAgentShortcuts(kind: $0, overrides: $1) },
            importClaude: { try FlockAgentShortcuts.importClaude(url: source) }
        )
        try await store.update {
            $0.bindings["chat:interrupt"] = ["alt+i"]
            $0.window["new_session"] = ["cmd+g"]
            $0.setAgent("codex", action: "chat:modelPicker", keys: ["alt+m"])
        }
        let data = Data("""
            {"bindings":[
                {"context":"Chat","bindings":{"alt+x":"chat:modelPicker"}},
                {"context":"Scroll","bindings":{"alt+k":"scroll:lineUp","j":"scroll:lineDown"}}
            ]}
            """.utf8)
        try data.write(to: source)
        _ = try await shortcuts.importKeys(from: .claude, settings: settings)
        func read() throws -> FlockShortcutFile {
            try JSONDecoder().decode(FlockShortcutFile.self, from: Data(contentsOf: store.url))
        }
        var file = try read()
        #expect(file.bindings["scroll:lineUp"]?.contains("alt+k") == true)
        #expect(file.bindings["scroll:lineDown"]?.contains("j") != true)
        #expect(file.agents["claude"]?["chat:modelPicker"]?.contains("alt+x") == true)
        #expect(file.agents["codex"]?["chat:modelPicker"] == ["alt+m"])
        #expect(file.bindings["chat:interrupt"] == ["alt+i"])
        #expect(file.window["new_session"] == ["cmd+g"])
        try await store.update { $0.setAgent("claude", action: "chat:modelPicker", keys: []) }
        #expect(try Data(contentsOf: source) == data)
        file = try read()
        try Data("{".utf8).write(to: source)
        await #expect(throws: (any Error).self) {
            try await shortcuts.importKeys(from: .claude, settings: settings)
        }
        #expect(try read() == file)
        #expect(try Data(contentsOf: source) == Data("{".utf8))
    }

    @Test func editRemoveAndReset() throws {
        var file = FlockShortcutFile()
        let editor = ShortcutEditor(file: file, prefixEnabled: true, agents: [])
        let rows = editor.groups.flatMap(\.rows)
        let split = try #require(rows.first { $0.id == .window("new_split") })
        let key = try #require(KeyChord(herdr: "cmd+g"))
        let edited = split.changing(split.sequences.first, to: [key])
        #expect(edited.count == split.sequences.count)
        #expect(edited.first == [key])
        split.id.set(editor.encoded(edited, for: split), in: &file)
        #expect(split.id.overridden(in: file))
        split.id.set(nil, in: &file)
        #expect(file == FlockShortcutFile())

        let exit = try #require(rows.first { $0.id == .chat(.exit) })
        #expect(editor.refusal([key], for: exit) != nil)
        #expect(editor.refusal(try #require(exit.defaults.first), for: exit) == nil)
        let removed = exit.changing(exit.sequences.first, to: nil)
        exit.id.set(editor.encoded(removed, for: exit), in: &file)
        #expect(file.chat.sequences(for: .exit).isEmpty)
        exit.id.set(nil, in: &file)
        #expect(file.chat == FlockShortcutFile().chat)
    }

    @Test func disabledPrefixCanBeRecordedAsADirectShortcut() throws {
        var file = FlockShortcutFile()
        file.window["open_in_terminal"] = ["ctrl+b"]
        let key = try #require(KeyChord(herdr: "ctrl+b"))
        let off = ShortcutEditor(file: file, prefixEnabled: false, agents: [])
        #expect(off.prefix == nil)
        #expect(off.windows.bindings.menuKeyEquivalent(for: .openInTerminal) == MacKeyEquivalent(key))
        let on = ShortcutEditor(file: file, prefixEnabled: true, agents: [])
        #expect(on.prefix == key)
        #expect(on.windows.bindings.menuKeyEquivalent(for: .openInTerminal) == nil)
    }

    @Test func warningsRespectScopeAndDisabledPrefixes() throws {
        var file = FlockShortcutFile()
        let kinds: [AgentKind] = [.claude, .codex]
        let agents = kinds.map { kind in
            (kind, kind.rawValue, FlockAgentShortcuts(kind: kind, overrides: ["chat:modelPicker": ["alt+g"]]))
        }
        func conflicts(_ id: ShortcutEditor.Target, enabled: Bool = true) throws -> [String] {
            let editor = ShortcutEditor(file: file, prefixEnabled: enabled, agents: agents)
            return try #require(editor.groups.flatMap(\.rows).first { $0.id == id }).conflicts.map(\.name)
        }
        let model = ShortcutEditor.Target.agent(.codex, "chat:modelPicker")
        #expect(try conflicts(model).isEmpty)
        file.bindings["scroll:top"] = ["alt+g"]
        #expect(try conflicts(model) == ["Chat / Scroll to Top"])
        #expect(try conflicts(.chat(.top)).count == 2)
        file.window["prefix"] = ["alt+g"]
        #expect(try conflicts(.chat(.top)).count > 2)
        #expect(try conflicts(.chat(.top), enabled: false).count == 2)
    }

    @Test func conflictsNameTheSharedKeysAndTheOtherRow() throws {
        var file = FlockShortcutFile()
        file.window["next_split"] = ["cmd+]", "ctrl+cmd+l"]
        file.window["next_session"] = ["ctrl+cmd+l"]
        let editor = ShortcutEditor(file: file, prefixEnabled: false, agents: [])
        let rows = editor.groups.flatMap(\.rows)
        let shared = [try #require(KeyChord(herdr: "ctrl+cmd+l"))]
        let split = try #require(rows.first { $0.id == .window("next_split") })
        #expect(split.conflicts == [.init(keys: shared, other: .window("next_session"), name: "Sessions / Next Session in Workspace")])
        let session = try #require(rows.first { $0.id == .window("next_session") })
        #expect(session.conflicts.map(\.other) == [.window("next_split")])
        let issue = try #require(editor.issues.first { $0.message.contains("cannot also run") })
        #expect(issue.target == .window("next_session"))
    }

    @Test func herdrImportReplacesChangedShortcutsAndNeverWritesBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FlockShortcutStore(directory: directory)
        try store.prepare()
        let shortcuts = FlockShortcuts(store: store, agent: { FlockAgentShortcuts(kind: $0, overrides: $1) }, importClaude: { [:] })
        try await store.update {
            $0.window["next_session"] = ["cmd+g"]
            $0.window["new_split"] = ["cmd+u"]
        }
        let source = directory.appending(path: "config.toml")
        let data = Data("[keys]\nnext_tab = \"ctrl+g\"\n".utf8)
        try data.write(to: source)
        #expect(try await shortcuts.importHerdr(from: source) == 1)
        let file = try JSONDecoder().decode(FlockShortcutFile.self, from: Data(contentsOf: store.url))
        #expect(file.window["next_session"]?.first == "ctrl+g")
        #expect(file.window["new_split"] == ["cmd+u"])
        #expect(try Data(contentsOf: source) == data)
        await #expect(throws: KeymapError.io(path: directory.appending(path: "missing.toml").path, reason: "not found")) {
            try await shortcuts.importHerdr(from: directory.appending(path: "missing.toml"))
        }
    }
}
