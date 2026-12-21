import Foundation

/// A Herdr chord as a macOS key equivalent, without AppKit or SwiftUI types.
///
/// UI code converts it: `KeyEquivalent(equivalent.character)` with `EventModifiers` from `modifiers`, or
/// `NSMenuItem.keyEquivalent = String(equivalent.character)` with `NSEvent.ModifierFlags`.
/// Modifier mapping: `ctrl` → Control, `shift` → Shift, `alt` → Option, `cmd` and `super` → Command.
public struct MacKeyEquivalent: Sendable, Hashable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let command = Modifiers(rawValue: 1 << 0)
        public static let shift = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let control = Modifiers(rawValue: 1 << 3)
    }

    /// Key equivalent character in AppKit convention: printable characters as is, special keys as the control
    /// characters and private-use function-key code points that `KeyEquivalent` and `NSMenuItem` use
    /// (`NSUpArrowFunctionKey` = U+F700, `NSF1FunctionKey` = U+F704, ...).
    public var character: Character
    public var modifiers: Modifiers

    public init(character: Character, modifiers: Modifiers) {
        self.character = character
        self.modifiers = modifiers
    }

    public init(_ chord: KeyChord) {
        var modifiers: Modifiers = []
        if chord.modifiers.contains(.ctrl) { modifiers.insert(.control) }
        if chord.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if chord.modifiers.contains(.alt) { modifiers.insert(.option) }
        if !chord.modifiers.isDisjoint(with: [.cmd, .super]) { modifiers.insert(.command) }
        self.init(character: Self.character(chord.key), modifiers: modifiers)
    }

    /// Menu notation in Apple order, e.g. `⌃⇧T`, `⌘⇧]`, `F9`.
    public var description: String { modifierGlyphs + Self.symbol(character) }

    /// Notation for Settings fields: modifier glyphs as in `description`, but Page Up, Page Down, Home and End
    /// spelled out, e.g. `⌃Page Up`, because their glyphs are hard to recognise.
    public var settingsDescription: String { modifierGlyphs + Self.settingsSymbol(character) }

    private var modifierGlyphs: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text
    }

    private static func settingsSymbol(_ character: Character) -> String {
        switch character {
        case "\u{F729}": "Home"
        case "\u{F72B}": "End"
        case "\u{F72C}": "Page Up"
        case "\u{F72D}": "Page Down"
        default: symbol(character)
        }
    }

    private static func character(_ key: KeyChord.Key) -> Character {
        switch key {
        case let .character(c): c
        case .enter: "\r"
        case .tab: "\t"
        case .esc: "\u{1B}"
        case .space: " "
        case .backspace: "\u{08}"
        case .delete: "\u{F728}"
        case .up: "\u{F700}"
        case .down: "\u{F701}"
        case .left: "\u{F702}"
        case .right: "\u{F703}"
        case .home: "\u{F729}"
        case .end: "\u{F72B}"
        case .pageUp: "\u{F72C}"
        case .pageDown: "\u{F72D}"
        case let .function(n): Character(UnicodeScalar(0xF704 + UInt32(n - 1)) ?? "?")
        }
    }

    private static func symbol(_ character: Character) -> String {
        switch character {
        case "\r": return "↩"
        case "\t": return "⇥"
        case "\u{1B}": return "⎋"
        case " ": return "Space"
        case "\u{08}": return "⌫"
        case "\u{F728}": return "⌦"
        case "\u{F700}": return "↑"
        case "\u{F701}": return "↓"
        case "\u{F702}": return "←"
        case "\u{F703}": return "→"
        case "\u{F729}": return "↖"
        case "\u{F72B}": return "↘"
        case "\u{F72C}": return "⇞"
        case "\u{F72D}": return "⇟"
        default:
            if let scalar = character.unicodeScalars.first, (0xF704...0xF70F).contains(scalar.value) {
                return "F\(scalar.value - 0xF704 + 1)"
            }
            return character.uppercased()
        }
    }
}
