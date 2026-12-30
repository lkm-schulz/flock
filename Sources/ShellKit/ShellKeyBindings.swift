import Foundation
import KeymapKit

/// Flock dispatches app and configured shortcuts together so both support prefix sequences and live edits.
///
/// HerdrView contract:
/// - `herdr` holds the `ShortcutPolicy` table of the keymap, reduced to targets with a `ShellCommand`; keys of
///   TUI-only actions and `[[keys.command]]` entries stay unbound, so they reach the focused terminal.
/// - App shortcuts (`appShortcuts`) are reserved: a Herdr one-chord shortcut on the same chord is dropped and
///   reported in `herdr.conflicts`, so ⌘W always closes the focused split. The menu runs app shortcuts; the window
///   key monitor runs `herdr` through `matcher()`.
/// - `menuKeyEquivalent(for:)` picks, in order: the first app shortcut, the first direct Herdr chord, a Mac-standard
///   chord. Commands with only prefix sequences get none.
/// - A menu item holds one key equivalent; `alternateAppCommand(for:)` names the command of a further app shortcut,
///   which the window key monitor runs.
public struct ShellKeyBindings: Sendable, Hashable {
    /// Fixed app shortcuts for commands Herdr has no binding for (window splits, chat and terminal toggle), first chord
    /// of a command first. ⌘\ and ⇧⌘\ follow the Ghostty split keys; both add a split to the flat list.
    /// ⌘P and ⇧⌘P follow VS Code Quick Open and Command Palette; ⌘K stays free for terminals, which clear the scrollback on ⌘K.
    public static let appShortcuts: [(command: ShellCommand, chord: KeyChord)] = [
        (.newSplit, KeyChord(.character("\\"), modifiers: .cmd)),
        (.newSplit, KeyChord(.character("\\"), modifiers: [.cmd, .shift])),
        (.closeSplit, KeyChord(.character("w"), modifiers: .cmd)),
        (.focusSplit(offset: 1), KeyChord(.character("]"), modifiers: .cmd)),
        (.focusSplit(offset: -1), KeyChord(.character("["), modifiers: .cmd)),
        (.toggleZoom, KeyChord(.enter, modifiers: [.cmd, .shift])),
        (.toggleChatTerminal, KeyChord(.character("t"), modifiers: [.cmd, .alt])),
        (.quickSwitch, KeyChord(.character("p"), modifiers: .cmd)),
        (.commandPalette, KeyChord(.character("p"), modifiers: [.cmd, .shift])),
    ]

    struct WindowBinding: Hashable, Sendable {
        let command: ShellCommand
        let sequence: [KeyChord]
        let title: String
    }

    let window: [WindowBinding]?
    public let herdr: ShortcutTable
    public let nativeSessions: Bool
    public var activeAppShortcuts: [(command: ShellCommand, chord: KeyChord)] {
        if let window {
            return window.compactMap { binding in
                binding.sequence.count == 1 ? (binding.command, binding.sequence[0]) : nil
            }
        }
        return Self.shortcuts(nativeSessions: nativeSessions)
    }

    init(window: [WindowBinding], herdr: ShortcutTable) {
        self.window = window
        self.herdr = herdr
        nativeSessions = true
    }

    private static func shortcuts(nativeSessions: Bool) -> [(command: ShellCommand, chord: KeyChord)] {
        appShortcuts.filter { !nativeSessions || $0.command != .toggleChatTerminal }
    }

    /// `prefixEnabled: false` leaves every prefix sequence to the terminal (`ShortcutPolicy.includePrefixed`).
    public init(keymap: Keymap, policy: ShortcutPolicy = .default, prefixEnabled: Bool = true, nativeSessions: Bool = false) {
        self.nativeSessions = nativeSessions
        window = nil
        var policy = policy
        policy.includePrefixed = policy.includePrefixed && prefixEnabled
        let table = policy.shortcuts(for: keymap)
        let reserved = Set(Self.shortcuts(nativeSessions: nativeSessions).map(\.chord.normalized))
        var herdr = ShortcutTable(conflicts: table.conflicts)
        for shortcut in table.shortcuts where ShellCommand(shortcut.target) != nil {
            if nativeSessions, ShellCommand(shortcut.target) == .herdrSplit(.down) { continue }
            if shortcut.sequence.count == 1, reserved.contains(shortcut.sequence[0]) {
                herdr.conflicts.append("\(shortcut.sequence[0]): reserved for the app")
            } else {
                herdr.shortcuts.append(shortcut)
            }
        }
        self.herdr = herdr
    }

    /// A matcher for the window key monitor; `.matched` shortcuts always map to a `ShellCommand`.
    public func matcher() -> SequenceMatcher { SequenceMatcher(herdr) }

    /// Every Herdr shortcut running `command`, in policy order.
    public func shortcuts(for command: ShellCommand) -> [Shortcut] {
        herdr.shortcuts.filter { ShellCommand($0.target) == command }
    }

    /// The command of an app shortcut that is not the first one of its command, so no menu item carries it.
    public static func alternateAppCommand(for chord: KeyChord) -> ShellCommand? {
        let chord = chord.normalized
        guard let index = appShortcuts.firstIndex(where: { $0.chord.normalized == chord }) else { return nil }
        let command = appShortcuts[index].command
        return appShortcuts.firstIndex { $0.command == command } == index ? nil : command
    }

    // A menu key equivalent would intercept these editing keys even in a terminal.
    static func chatOnly(_ command: ShellCommand, chord: KeyChord) -> Bool {
        guard case .cycleSession = command, chord.modifiers == .ctrl else { return false }
        return chord.key == .character("h") || chord.key == .character("l")
    }

    /// Keys of `command` for display: the menu key equivalent, else the first prefix sequence.
    public func keysDescription(for command: ShellCommand) -> String? {
        if let key = menuKeyEquivalent(for: command) { return key.description }
        let sequences = window?.filter { $0.command == command }.map(\.sequence) ?? shortcuts(for: command).map(\.sequence)
        return sequences.first { $0.count > 1 }.map { $0.map { MacKeyEquivalent($0).description }.joined(separator: " ") }
    }

    public func menuKeyEquivalent(for command: ShellCommand) -> MacKeyEquivalent? {
        if let window {
            return window.first {
                $0.command == command && $0.sequence.count == 1 && !Self.chatOnly(command, chord: $0.sequence[0])
            }.map { MacKeyEquivalent($0.sequence[0]) }
        }
        if let app = activeAppShortcuts.first(where: { $0.command == command }) { return MacKeyEquivalent(app.chord) }
        return ShortcutTable.menuKeyEquivalent(among: shortcuts(for: command))
    }
}
