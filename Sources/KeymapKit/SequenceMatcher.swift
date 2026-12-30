import Foundation

/// Matches key presses against one- and two-chord shortcuts (Herdr prefix sequences). Pure state machine over
/// `ChordSequenceMatcher` without a timeout.
///
/// Contract:
/// - `handle` takes one key press, already converted to a `KeyChord` (letters lowercase, `shift` as a modifier).
/// - Idle: a chord that starts a two-chord sequence enters the pending state (`.pending`), even when a one-chord
///   shortcut uses the same chord; else a one-chord shortcut returns `.matched`; else `.unmatched` (the caller passes
///   the key on, e.g. to the terminal).
/// - Pending: the next chord completes a sequence (`.matched`) or ends the pending state without a match
///   (`.cancelled`; the caller swallows the key, as Herdr does for an unbound key in prefix mode). Either way the
///   matcher is idle again.
/// - `handle(_:textInputFocused: true)` while idle returns `.unmatched` for chords `TextInputPolicy` leaves to the
///   text input, without changing state; a pending sequence still completes.
/// - `reset()` returns to idle; call it when the window or view that feeds the matcher loses focus.
public struct SequenceMatcher: Sendable {
    public enum Result: Sendable, Hashable {
        case matched(Shortcut)
        case pending
        case cancelled
        case unmatched
    }

    private var matcher: ChordSequenceMatcher<Shortcut>

    /// Later duplicates of a sequence are ignored; `ShortcutPolicy` already removes them.
    public init(_ shortcuts: [Shortcut]) {
        matcher = ChordSequenceMatcher(shortcuts.map { (sequence: $0.sequence, target: $0) })
    }

    public init(_ table: ShortcutTable) {
        self.init(table.shortcuts)
    }

    public var pendingChord: KeyChord? { matcher.pending.first }

    public var isPending: Bool { matcher.isPending }

    /// `textInputFocused`: a text input (prompt bar, search field) has keyboard focus.
    public mutating func handle(_ chord: KeyChord, textInputFocused: Bool = false) -> Result {
        if textInputFocused, !isPending, TextInputPolicy.textInputKeeps(chord) { return .unmatched }
        switch matcher.handle(chord) {
        case let .matched(shortcut, _): return .matched(shortcut)
        case .pending: return .pending
        case .cancelled: return .cancelled
        case .unmatched: return .unmatched
        }
    }

    public mutating func reset() {
        matcher.reset()
    }
}

/// Which chords a focused text input keeps instead of Herdr shortcuts. Pure.
///
/// The text input keeps typing and text editing: unmodified and shift-only keys (characters, arrows, Return, Tab,
/// Escape), except function keys; and the Mac text commands ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z, ⌘ or ⌥ with an arrow, ⌘⌫, ⌘⌦, ⌥⌫,
/// ⌥⌦ (with shift, or the other of ⌘ and ⌥). Every other chord stays a shortcut: control chords (the Herdr prefix
/// works while typing, as in a terminal), other command chords, other option chords (Herdr `alt+h`, `alt+1`),
/// function keys. A shortcut chord nothing binds still reaches the text input, since the matcher returns `.unmatched`
/// for it; so an unbound option character such as QWERTZ ⌥L = `@` still types.
public enum TextInputPolicy {
    public static func textInputKeeps(_ chord: KeyChord) -> Bool {
        let chord = chord.normalized
        if case .function = chord.key { return false }
        if chord.modifiers.contains(.ctrl) { return false }
        switch chord.key {
        case .left, .right, .up, .down, .backspace, .delete: return true
        case let .character(c) where chord.modifiers.contains(.cmd): return "acvxz".contains(c)
        default: return !chord.modifiers.contains(.cmd) && !chord.modifiers.contains(.alt)
        }
    }
}
