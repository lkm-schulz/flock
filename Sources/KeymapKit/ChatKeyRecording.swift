import Foundation

/// Single-chord editing of the chat keymap, as the key recorder of Settings › Chat Keys does it. Pure.
///
/// Contract:
/// - `input(_:)` interprets a key press while recording: Escape without modifiers cancels, Delete or Backspace without
///   modifiers removes the binding being recorded, every other chord is a candidate binding.
/// - `refusal(_:)` names why a chord cannot bind a chat action: it types or edits text in the prompt
///   (`ChatKeymap.editsText`, the rule of the import), or it holds Command (the window key dispatcher leaves Command
///   chords to macOS and the menus, so the chat keymap never sees them). Nil for a chord that can bind.
/// - The `ChatKeymap` edits return a new keymap and leave every other action alone; `recording` throws the refusal.
public enum ChatKeyRecording {
    public enum Input: Sendable, Hashable {
        case cancel
        case remove
        case chord(KeyChord)
    }

    public enum Refusal: Error, Sendable, Hashable {
        case editsText(KeyChord)
        case command(KeyChord)

        public var message: String {
            switch self {
            case let .editsText(chord): "\(MacKeyEquivalent(chord).settingsDescription) types or edits text in the prompt."
            case let .command(chord): "\(MacKeyEquivalent(chord).settingsDescription) holds Command; Command shortcuts belong to the menus."
            }
        }
    }

    public static func input(_ chord: KeyChord) -> Input {
        let chord = chord.normalized
        guard chord.modifiers.isEmpty else { return .chord(chord) }
        switch chord.key {
        case .esc: return .cancel
        case .backspace, .delete: return .remove
        default: return .chord(chord)
        }
    }

    public static func refusal(_ chord: KeyChord) -> Refusal? {
        let chord = chord.normalized
        if chord.modifiers.contains(.cmd) { return .command(chord) }
        if ChatKeymap.editsText(chord) { return .editsText(chord) }
        return nil
    }
}

extension ChatKeymap {
    /// `chord` bound to `action`: in place of the binding `replacing` when given and bound, else appended. A chord the
    /// action already has stays in its first position.
    public func recording(
        _ chord: KeyChord, for action: ChatKeyAction, replacing: [KeyChord]? = nil
    ) throws(ChatKeyRecording.Refusal) -> ChatKeymap {
        if let refusal = ChatKeyRecording.refusal(chord) { throw refusal }
        var sequences = sequences(for: action)
        if let replacing, let index = sequences.firstIndex(of: replacing.map(\.normalized)) {
            sequences[index] = [chord]
        } else {
            sequences.append([chord])
        }
        var result = self
        result.set(sequences, for: action)
        return result
    }

    public func removing(_ sequence: [KeyChord], from action: ChatKeyAction) -> ChatKeymap {
        var result = self
        result.set(sequences(for: action).filter { $0 != sequence.map(\.normalized) }, for: action)
        return result
    }

    /// `action` with the bindings of `ChatKeymap.defaults`.
    public func restoringDefault(for action: ChatKeyAction) -> ChatKeymap {
        var result = self
        result.set(Self.defaults.sequences(for: action), for: action)
        return result
    }

    public func isDefault(_ action: ChatKeyAction) -> Bool {
        sequences(for: action) == Self.defaults.sequences(for: action)
    }
}
