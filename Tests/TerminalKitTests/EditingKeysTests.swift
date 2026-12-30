import TerminalKit
import Testing

@Suite struct EditingKeysTests {
    @Test(arguments: [
        (TerminalEditingKeys.Key.backspace, TerminalEditingKeys.Modifiers.command, [UInt8]([0x15])),
        (.backspace, .option, [0x1B, 0x7F]),
        (.forwardDelete, .command, [0x0B]),
        (.forwardDelete, .option, [0x1B, 0x64]),
        (.leftArrow, .command, [0x01]),
        (.rightArrow, .command, [0x05]),
        (.leftArrow, .option, [0x1B, 0x62]),
        (.rightArrow, .option, [0x1B, 0x66]),
        (.returnKey, .shift, [0x1B, 0x0D]),
    ])
    func editingShortcutSendsLineEditorBytes(
        key: TerminalEditingKeys.Key, modifiers: TerminalEditingKeys.Modifiers, bytes: [UInt8]
    ) {
        #expect(TerminalEditingKeys.bytes(for: key, modifiers: modifiers) == bytes)
    }

    @Test(arguments: [
        (.backspace, []),
        (.leftArrow, []),
        (.leftArrow, [.command, .shift]),
        (.leftArrow, [.command, .option]),
        (.backspace, .control),
        (.rightArrow, [.option, .shift]),
        (.returnKey, []),
        (.returnKey, [.shift, .option]),
        (.returnKey, .command),
    ] as [(TerminalEditingKeys.Key, TerminalEditingKeys.Modifiers)])
    func otherCombinationsKeepTerminalEncoding(key: TerminalEditingKeys.Key, modifiers: TerminalEditingKeys.Modifiers) {
        #expect(TerminalEditingKeys.bytes(for: key, modifiers: modifiers) == nil)
    }
}
