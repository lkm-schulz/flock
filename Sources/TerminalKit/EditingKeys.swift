/// macOS text editing shortcuts translated to the bytes a shell or line editor binds to the same edit. Pure.
///
/// The five Ghostty defaults ("natural text editing" keybinds in Ghostty `Config.zig`) plus Option-Backspace, which
/// the Ghostty legacy encoder sends as ESC DEL, and two Forward Delete equivalents that Ghostty leaves unbound.
/// The bytes are the same whether or not the pane app enabled the kitty keyboard protocol: Ghostty applies these
/// bindings before key encoding, and readline-style editors accept the legacy bytes in either mode.
///
/// Shift-Return sends ESC CR, the newline key that Claude Code `/terminal-setup` configures in terminals without
/// modified-key encoding. The mirror cannot send the kitty encoding (`CSI 13;2u`) that Ghostty sends, because Herdr
/// frames do not carry the keyboard mode of the pane app, and a plain CR submits the prompt.
public enum TerminalEditingKeys {
    public enum Key: Sendable, Hashable {
        case backspace
        case forwardDelete
        case leftArrow
        case rightArrow
        case returnKey
    }

    /// Modifier keys held with the key; Caps Lock, Fn and the numeric pad flag do not count.
    public struct Modifiers: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 1 << 0)
        public static let control = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    /// Bytes for `key` held with exactly `modifiers`, or nil when the combination is no editing shortcut and the
    /// terminal encodes the key as usual.
    public static func bytes(for key: Key, modifiers: Modifiers) -> [UInt8]? {
        switch (key, modifiers) {
        case (.backspace, .command): [0x15] // Ctrl-U: delete to line start
        case (.backspace, .option): [0x1B, 0x7F] // ESC DEL: delete word back
        case (.forwardDelete, .command): [0x0B] // Ctrl-K: delete to line end
        case (.forwardDelete, .option): [0x1B, 0x64] // ESC d: delete word forward
        case (.leftArrow, .command): [0x01] // Ctrl-A: line start
        case (.rightArrow, .command): [0x05] // Ctrl-E: line end
        case (.leftArrow, .option): [0x1B, 0x62] // ESC b: word back
        case (.rightArrow, .option): [0x1B, 0x66] // ESC f: word forward
        case (.returnKey, .shift): [0x1B, 0x0D] // ESC CR: newline in Claude Code, zsh and fish
        default: nil
        }
    }
}
