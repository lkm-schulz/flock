import AgentKit
import KeymapKit
import Testing

@Suite struct ChatKeySyncTests {
    private let k = [KeyChord(.character("k"))]
    private let up = [KeyChord(.up)]
    private let ctrlU = [KeyChord(.character("u"), modifiers: .ctrl)]
    private let pageUp = [KeyChord(.pageUp)]
    private let cmdUp = [KeyChord(.up, modifiers: .cmd)]

    @Test func importSkipsTextEditingKeysAndKeepsOtherActions() {
        let (keymap, skipped) = ChatKeySync.imported(
            [.lineUp: [up, k], .halfPageUp: [ctrlU]], into: .defaults, actions: [.lineUp, .halfPageUp]
        )
        #expect(keymap.sequences(for: .lineUp).isEmpty)
        #expect(keymap.sequences(for: .halfPageUp) == [ctrlU])
        #expect(keymap.sequences(for: .pageUp) == [pageUp])
        #expect(Set(skipped) == [.init(action: .lineUp, sequence: up), .init(action: .lineUp, sequence: k)])
    }

    @Test func exportKeepsHarnessTextKeysAndSkipsInexpressible() {
        var keymap = ChatKeymap.defaults
        keymap.set([cmdUp, ctrlU], for: .lineUp)
        let (bindings, skipped) = ChatKeySync.exported(
            keymap, over: [.lineUp: [up, k, ctrlU]], actions: [.lineUp, .pageUp], canExpress: { !$0[0].modifiers.contains(.cmd) }
        )
        #expect(bindings[.lineUp] == [ctrlU, up, k])
        #expect(bindings[.pageUp] == [pageUp])
        #expect(skipped == [.init(action: .lineUp, sequence: cmdUp)])
    }

    @Test func importAfterExportGivesTheSameKeymap() {
        var keymap = ChatKeymap.defaults
        keymap.set([ctrlU], for: .halfPageUp)
        let harness: [ChatKeyAction: [[KeyChord]]] = [.halfPageUp: [k], .pageUp: []]
        let actions: [ChatKeyAction] = [.halfPageUp, .pageUp]
        let exported = ChatKeySync.exported(keymap, over: harness, actions: actions, canExpress: { _ in true }).bindings
        #expect(ChatKeySync.imported(exported, into: keymap, actions: actions).keymap == keymap)
    }
}
