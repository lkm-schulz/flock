import AgentKit
import ClaudeKit
import Foundation
import KeymapKit
import Testing

@Suite struct FlockAgentShortcutsTests {
    @Test func onlyNativeDefaults() throws {
        let shortcuts = FlockAgentShortcuts(kind: .claude, overrides: [:])
        let native = AgentKeymap(claude: .defaults)
        for row in shortcuts.rows {
            #expect(row.defaults == native.sequences(named: row.id))
            #expect(row.sequences == shortcuts.keymap.sequences(named: row.id))
        }
        #expect(shortcuts.keymap.routing.allSatisfy { $0.action != nil && $0.action != .sendKeys })
        #expect(shortcuts.keymap.menuItems.allSatisfy { $0.action != .sendKeys })
        #expect(shortcuts.keymap.action(named: "chat:cycleMode", capabilities: [.cycleMode]) == .cycleMode)
        #expect(shortcuts.keymap.action(named: "history:previous", capabilities: []) == .history(offset: -1))
        #expect(shortcuts.keymap.sequences(named: "chat:externalEditor").map(ChatKeymap.text).contains("ctrl+x ctrl+e"))
    }

    @Test func localOverrides() {
        let shortcuts = FlockAgentShortcuts(kind: .claude, overrides: [
            "chat:modelPicker": ["opt+m", "alt+m", "ctrl+x ctrl+p", "x", "cmd+v", "invalid"],
            "chat:fastMode": [],
            "chat:sendNow": ["alt+j"],
        ])
        #expect(shortcuts.keymap.sequences(named: "chat:modelPicker").map(ChatKeymap.text) == ["alt+m", "ctrl+x ctrl+p"])
        #expect(shortcuts.keymap.issues.count == 3)
        #expect(shortcuts.keymap.sequences(named: "chat:fastMode").isEmpty)
        #expect(shortcuts.keymap.sequences(named: "chat:sendNow").isEmpty)
    }

    @Test func queueShortcutSharesTheEditorPrefix() {
        for kind in [AgentKind.claude, .codex, .antigravity] {
            let map = FlockAgentShortcuts(kind: kind, overrides: [:]).keymap
            var matcher = map.matcher()
            let prefix = KeyChord(.character("x"), modifiers: .ctrl)
            let enter = KeyChord(.enter)
            #expect(matcher.handle(prefix) == .pending)
            #expect(matcher.handle(enter) == .matched("chat:queueSubmit", sequence: [prefix, enter]))
            if kind == .claude {
                let editor = KeyChord(.character("e"), modifiers: .ctrl)
                #expect(matcher.handle(prefix) == .pending)
                #expect(matcher.handle(editor) == .matched("chat:externalEditor", sequence: [prefix, editor]))
            }
            #expect(map.action(named: "chat:queueSubmit", capabilities: [.queuedPrompts]) == .queueSubmit)
            #expect(map.action(named: "chat:queueSubmit", capabilities: []) == nil)
        }
    }

    @Test func antigravityStartsUnboundExceptQueue() {
        let shortcuts = FlockAgentShortcuts(kind: .antigravity, overrides: ["chat:modelPicker": ["alt+m"]])
        #expect(shortcuts.rows.allSatisfy { $0.id == "chat:queueSubmit" || $0.defaults.isEmpty })
        #expect(shortcuts.keymap.routing.count == 2)
        #expect(shortcuts.keymap.action(named: "chat:modelPicker", capabilities: []) == .openMenu(.model))
        #expect(shortcuts.rows.contains { $0.id == "chat:cycleMode" })
    }

    @Test func codexUsesNativeActionsAndKeepsLocalOverrides() {
        let map = FlockAgentShortcuts(kind: .codex, overrides: ["chat:modelPicker": ["alt+m"]]).keymap
        #expect(map.sequences(named: "history:previous").contains([KeyChord(.up)]))
        #expect(map.sequences(named: "history:next").contains([KeyChord(.down)]))
        #expect(map.sequences(named: "chat:externalEditor").map(ChatKeymap.text) == ["ctrl+g"])
        #expect(map.sequences(named: "chat:cycleMode") == [[KeyChord(.tab, modifiers: .shift)]])
        #expect(map.action(named: "chat:cycleMode", capabilities: [.cycleMode]) == .cycleMode)
        #expect(map.action(named: "chat:modelPicker", capabilities: []) == .openMenu(.model))
        #expect(map.routing.contains { $0.sequence == [KeyChord(.esc)] && $0.action == .cancel })
        let custom = FlockAgentShortcuts(kind: .codex, overrides: ["history:previous": []])
        #expect(custom.keymap.sequences(named: "history:previous").isEmpty)
    }

    @Test func readOnce() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let json = """
        {"bindings":[
            {"context":"Chat","bindings":{
                "meta+p":null, "meta+o":null, "alt+m":"command:model", "alt+t":"chat:thinkingToggle",
                "ctrl+x ctrl+l":"command:compact", "alt+e":"command:effort",
                "a":"command:typed", "cmd+l":"command:menu"
            }},
            {"context":"Global","bindings":{"alt+m":"command:shadowed"}},
            {"context":"Scroll","bindings":{"alt+u":"command:scroll"}}
        ]}
        """
        try json.write(to: url, atomically: true, encoding: .utf8)
        let snapshot = try FlockAgentShortcuts.importClaude(url: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == json)
        try "{}".write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: AgentError.self) { try FlockAgentShortcuts.importClaude(url: url) }
        let imported = FlockAgentShortcuts(kind: .claude, overrides: snapshot)
        #expect(snapshot["chat:modelPicker"] == ["alt+m"])
        #expect(snapshot["chat:fastMode"] == [])
        #expect(snapshot["command:effort"] == ["alt+e"])
        #expect(snapshot["command:compact"] == ["ctrl+x ctrl+l"])
        #expect(snapshot["chat:cycleMode"] == ["shift+tab"])
        #expect(snapshot["history:previous"] == ["up"])
        #expect(snapshot["chat:thinkingToggle"] == nil)
        #expect(imported.keymap.issues.isEmpty)
        #expect(imported.keymap.action(named: "command:compact", capabilities: [.slashCommands]) == .slashCommand("compact"))
        #expect(imported.keymap.menuItems.filter { $0.section == .commands }.map(\.title) == ["/compact"])
    }
}
