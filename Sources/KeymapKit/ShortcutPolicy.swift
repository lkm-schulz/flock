import Foundation

/// What a shortcut runs.
public enum ShortcutTarget: Sendable, Hashable {
    case action(HerdrAction)
    case command(KeyCommand)

    /// Name for Settings: `switch_tab` with index 3 becomes "Switch Tab 3"; a `[[keys.command]]` entry shows its
    /// command line.
    public var title: String {
        switch self {
        case let .command(command):
            return "Run “\(command.command)”"
        case let .action(action):
            let words = action.configKey.split(separator: "_").map { $0.capitalized }.joined(separator: " ")
            return action.index.map { "\(words) \($0)" } ?? words
        }
    }
}

/// A key sequence bound to a target in the app.
public struct Shortcut: Sendable, Hashable {
    public enum Origin: Sendable, Hashable {
        /// Chord from the Herdr keymap, taken literally.
        case herdr
        /// Mac-standard chord added by `ShortcutPolicy.macStandard`.
        case macStandard
    }

    /// One chord (direct) or two chords (prefix, then key). Chords are normalized (`super` folded into `cmd`).
    public var sequence: [KeyChord]
    public var target: ShortcutTarget
    public var origin: Origin

    public init(sequence: [KeyChord], target: ShortcutTarget, origin: Origin) {
        self.sequence = sequence.map(\.normalized)
        self.target = target
        self.origin = origin
    }

    /// Key equivalent for menus and `keyboardShortcut`; nil for two-step sequences, which only `SequenceMatcher`
    /// handles.
    public var keyEquivalent: MacKeyEquivalent? {
        sequence.count == 1 ? MacKeyEquivalent(sequence[0]) : nil
    }
}

/// Which shortcuts the app registers for a Herdr keymap.
///
/// Rules, applied by `shortcuts(for:)`:
/// 1. Actions in `excluded` get no shortcut.
/// 2. With `includeDirect`, every direct Herdr trigger becomes a one-chord shortcut, taken literally
///    (`ctrl+shift+t` stays ⌃⇧T).
/// 3. With `includePrefixed`, every `prefix+<key>` trigger becomes the two-chord sequence `[prefix, key]`.
/// 4. `macStandard` chords are added after the Herdr ones, unless the chord already starts a Herdr sequence
///    (the user config wins over Mac conventions).
/// 5. A sequence bound to several targets keeps the first one in output order; the rest are reported in
///    `ShortcutTable.conflicts`. A one-chord shortcut equal to the first chord of a sequence (normally the prefix) is
///    unreachable, dropped and reported too.
/// Output order: actions in `HerdrAction.simpleActions` order, then indexed actions by family and index, then
/// `[[keys.command]]` entries.
public struct ShortcutPolicy: Sendable, Hashable {
    public var includeDirect: Bool
    public var includePrefixed: Bool
    /// Extra chords per action, normally Mac conventions for the same action.
    public var macStandard: [HerdrAction: [KeyChord]]
    public var excluded: Set<HerdrAction>

    public init(
        includeDirect: Bool = true, includePrefixed: Bool = true, macStandard: [HerdrAction: [KeyChord]] = [:],
        excluded: Set<HerdrAction> = []
    ) {
        self.includeDirect = includeDirect
        self.includePrefixed = includePrefixed
        self.macStandard = macStandard
        self.excluded = excluded
    }

    /// Mac conventions for actions with a standard equivalent: new tab ⌘T, next / previous tab ⌘⇧] / ⌘⇧[,
    /// tab 1-9 ⌘1-⌘9, toggle sidebar ⌃⌘S.
    /// ⌘W is absent on purpose: the app owns it (close the focused split, then the window); `close_tab` keeps only
    /// its Herdr chords.
    public static let macConventions: [HerdrAction: [KeyChord]] = {
        var table: [HerdrAction: [KeyChord]] = [
            .newTab: [KeyChord(.character("t"), modifiers: .cmd)],
            .nextTab: [KeyChord(.character("]"), modifiers: [.cmd, .shift])],
            .previousTab: [KeyChord(.character("["), modifiers: [.cmd, .shift])],
            .toggleSidebar: [KeyChord(.character("s"), modifiers: [.ctrl, .cmd])],
        ]
        for i in 1...9 { table[.switchTab(i)] = [KeyChord(.character(Character(String(i))), modifiers: .cmd)] }
        return table
    }()

    /// Actions that are no global shortcut in the app: navigate-mode keys (local to a Herdr mode) and
    /// `remote_image_paste` (only active in `herdr --remote`; the app pastes images itself).
    public static let modeLocalActions: Set<HerdrAction> = Set(HerdrAction.simpleActions.filter(\.isNavigateMode))
        .union([.remoteImagePaste])

    /// Literal Herdr chords plus Mac conventions.
    public static let `default` = ShortcutPolicy(macStandard: macConventions, excluded: modeLocalActions)

    /// Literal Herdr chords only.
    public static let herdrOnly = ShortcutPolicy(excluded: modeLocalActions)

    public func shortcuts(for keymap: Keymap) -> ShortcutTable {
        var candidates: [Shortcut] = []
        for action in Self.orderedActions where !excluded.contains(action) {
            for trigger in keymap.bindings[action] ?? [] {
                if let sequence = sequence(trigger, prefix: keymap.prefix) {
                    candidates.append(Shortcut(sequence: sequence, target: .action(action), origin: .herdr))
                }
            }
        }
        for command in keymap.commands {
            if let sequence = sequence(command.trigger, prefix: keymap.prefix) {
                candidates.append(Shortcut(sequence: sequence, target: .command(command), origin: .herdr))
            }
        }
        let herdrStarts = Set(candidates.compactMap(\.sequence.first))
        for action in Self.orderedActions where !excluded.contains(action) {
            for chord in macStandard[action] ?? [] where !herdrStarts.contains(chord.normalized) {
                candidates.append(Shortcut(sequence: [chord], target: .action(action), origin: .macStandard))
            }
        }

        var table = ShortcutTable()
        var bound: [[KeyChord]: ShortcutTarget] = [:]
        let sequenceStarts = Set(candidates.filter { $0.sequence.count > 1 }.compactMap(\.sequence.first))
        for shortcut in candidates {
            if shortcut.sequence.count == 1, sequenceStarts.contains(shortcut.sequence[0]) {
                table.conflicts.append(
                    "\(shortcut.sequence[0]): \(Self.name(shortcut.target)) unreachable, the chord starts a sequence"
                )
                continue
            }
            if let existing = bound[shortcut.sequence] {
                if existing != shortcut.target {
                    table.conflicts.append(
                        "\(shortcut.sequence.map(\.description).joined(separator: " ")): "
                            + "\(Self.name(shortcut.target)) shadowed by \(Self.name(existing))"
                    )
                }
                continue
            }
            bound[shortcut.sequence] = shortcut.target
            table.shortcuts.append(shortcut)
        }
        return table
    }

    private func sequence(_ trigger: KeyTrigger, prefix: KeyChord) -> [KeyChord]? {
        switch trigger {
        case let .direct(chord): includeDirect ? [chord] : nil
        case let .afterPrefix(chord): includePrefixed ? [prefix, chord] : nil
        }
    }

    private static let orderedActions: [HerdrAction] = HerdrAction.simpleActions
        + (1...9).map(HerdrAction.switchTab) + (1...9).map(HerdrAction.switchWorkspace)
        + (1...9).map(HerdrAction.focusAgent)

    private static func name(_ target: ShortcutTarget) -> String {
        switch target {
        case let .action(action): action.index.map { "\(action.configKey) \($0)" } ?? action.configKey
        case let .command(command): "command \"\(command.command)\""
        }
    }
}

/// Shortcuts resolved by a `ShortcutPolicy`.
public struct ShortcutTable: Sendable, Hashable {
    /// Unique sequences in policy order.
    public var shortcuts: [Shortcut] = []
    /// Human-readable lines for sequences dropped because an earlier shortcut already used them.
    public var conflicts: [String] = []

    public init(shortcuts: [Shortcut] = [], conflicts: [String] = []) {
        self.shortcuts = shortcuts
        self.conflicts = conflicts
    }

    /// Every shortcut of `target` in policy order.
    public func shortcuts(for target: ShortcutTarget) -> [Shortcut] {
        shortcuts.filter { $0.target == target }
    }

    /// The key equivalent a menu item shows for `target`: `menuKeyEquivalent(among:)` of its shortcuts.
    public func menuKeyEquivalent(for target: ShortcutTarget) -> MacKeyEquivalent? {
        Self.menuKeyEquivalent(among: shortcuts(for: target))
    }

    /// The key equivalent a menu shows for one target with `shortcuts`: the first direct Herdr chord, so the menu
    /// teaches the chord the user configured in Herdr; else the first Mac-standard chord; nil when the target has only
    /// prefix sequences. Every shortcut stays active either way.
    public static func menuKeyEquivalent(among shortcuts: [Shortcut]) -> MacKeyEquivalent? {
        let direct = shortcuts.filter { $0.sequence.count == 1 }
        return (direct.first { $0.origin == .herdr } ?? direct.first)?.keyEquivalent
    }
}
