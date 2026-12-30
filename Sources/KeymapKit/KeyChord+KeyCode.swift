import Foundation

extension KeyChord {
    /// Modifier bits of `NSEvent.ModifierFlags.rawValue` (device-independent masks, stable AppKit values).
    public enum EventModifierMask {
        public static let shift: UInt = 1 << 17
        public static let control: UInt = 1 << 18
        public static let option: UInt = 1 << 19
        public static let command: UInt = 1 << 20
    }

    /// The chord for a key press, from `NSEvent` fields; nil for keys Herdr cannot name (modifier keys alone,
    /// keypad keys other than Enter, media keys).
    ///
    /// - `keyCode`: virtual key code (`kVK_*`). Decides keys without a printable character (Enter, Tab, Space,
    ///   arrows, function keys) and shifted ASCII symbols: those resolve by physical position on a US-ANSI keyboard,
    ///   so shift keeps the key, as Herdr names it: shift+[ yields `shift+[`, not `{`; US shift+1 yields `shift+1`.
    /// - `modifierFlags`: `NSEvent.ModifierFlags.rawValue`; only shift, control, option and command count
    ///   (`EventModifierMask`).
    /// - `charactersIgnoringModifiers`: decides every other key, so letters (any script), digits and unshifted
    ///   symbols follow the active layout as in a terminal: QWERTZ `ü`, `ö`, `+` and `z`, AZERTY `é` and `&`.
    ///
    /// Limitation: a Herdr binding to a symbol the layout types only with shift (`ctrl+plus` on US-ANSI) does not
    /// match, since US shift+= is `ctrl+shift+=`.
    public init?(keyCode: UInt16, modifierFlags: UInt, charactersIgnoringModifiers: String?) {
        var modifiers: Modifiers = []
        if modifierFlags & EventModifierMask.shift != 0 { modifiers.insert(.shift) }
        if modifierFlags & EventModifierMask.control != 0 { modifiers.insert(.ctrl) }
        if modifierFlags & EventModifierMask.option != 0 { modifiers.insert(.alt) }
        if modifierFlags & EventModifierMask.command != 0 { modifiers.insert(.cmd) }

        if let key = Self.specialKeys[keyCode] {
            self.init(key, modifiers: modifiers)
            return
        }
        // Control characters, whitespace and AppKit private-use function key characters (U+F700...) name no key.
        let typed = charactersIgnoringModifiers.flatMap { $0.count == 1 ? $0.first : nil }.flatMap { character in
            character.isWhitespace || !character.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F && $0.value < 0xF700 })
                ? nil : character
        }
        let shiftedSymbol = typed.map { modifiers.contains(.shift) && $0.isASCII && !$0.isLetter && !$0.isNumber } ?? false
        if let typed, !shiftedSymbol {
            self.init(.character(typed.lowercased().first ?? typed), modifiers: modifiers)
        } else if let character = Self.ansiCharacters[keyCode] {
            self.init(.character(character), modifiers: modifiers)
        } else if let typed {
            self.init(.character(typed), modifiers: modifiers)
        } else {
            return nil
        }
    }

    /// `kVK_*` code → Herdr key for keys without a printable character.
    static let specialKeys: [UInt16: Key] = {
        var table: [UInt16: Key] = [
            36: .enter, 76: .enter, 48: .tab, 49: .space, 51: .backspace, 53: .esc, 117: .delete,
            123: .left, 124: .right, 125: .down, 126: .up,
            116: .pageUp, 121: .pageDown, 115: .home, 119: .end,
        ]
        let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (offset, code) in functionKeys.enumerated() { table[code] = .function(offset + 1) }
        return table
    }()

    /// `kVK_*` code → unshifted character on a US-ANSI keyboard.
    static let ansiCharacters: [UInt16: Character] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q",
        13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
        24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i",
        35: "p", 37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n", 46: "m",
        47: ".", 50: "`",
    ]
}

extension KeyChord {
    /// `NSEvent` fields of a key press that `init(keyCode:modifierFlags:charactersIgnoringModifiers:)` reads back as
    /// this chord, for synthesized key events; nil for characters without a key on a US-ANSI keyboard.
    /// `characters` holds the AppKit character of keys without a printable one (Escape U+1B, arrows U+F700...), as
    /// key bindings of text views match on it.
    public var keyEvent: (keyCode: UInt16, modifierFlags: UInt, characters: String)? {
        var flags: UInt = 0
        if modifiers.contains(.shift) { flags |= EventModifierMask.shift }
        if modifiers.contains(.ctrl) { flags |= EventModifierMask.control }
        if modifiers.contains(.alt) { flags |= EventModifierMask.option }
        if modifiers.contains(.cmd) || modifiers.contains(.super) { flags |= EventModifierMask.command }
        switch key {
        case let .character(character):
            guard let code = Self.ansiCharacters.first(where: { $0.value == character })?.key else { return nil }
            return (code, flags, String(character))
        default:
            guard let code = Self.specialKeys.first(where: { $0.value == key && $0.key != 76 })?.key,
                  let scalar = Self.eventCharacter(key).flatMap(Unicode.Scalar.init) else { return nil }
            return (code, flags, String(Character(scalar)))
        }
    }

    /// AppKit character of a key without a printable character (`NSUpArrowFunctionKey` and so on).
    private static func eventCharacter(_ key: Key) -> UInt32? {
        switch key {
        case .character: nil
        case .enter: 0x0D
        case .tab: 0x09
        case .esc: 0x1B
        case .space: 0x20
        case .backspace: 0x7F
        case .delete: 0xF728
        case .up: 0xF700
        case .down: 0xF701
        case .left: 0xF702
        case .right: 0xF703
        case .home: 0xF729
        case .end: 0xF72B
        case .pageUp: 0xF72C
        case .pageDown: 0xF72D
        case let .function(n): 0xF704 + UInt32(n - 1)
        }
    }
}
