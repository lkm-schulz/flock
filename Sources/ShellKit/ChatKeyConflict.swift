import Foundation
import KeymapKit

/// Why a binding of a chat action may not run that action in a focused chat, under the `WindowKeyDispatcher` policy.
/// Pure.
///
/// Contract of `conflicts(of:for:in:bindings:)`:
/// - `.herdr`: a Herdr shortcut (`ShellKeyBindings`) takes the first chord of the sequence, with the prompt focused or
///   without; Herdr is tried before the chat keymap, so the action never sees the sequence.
/// - `.herdrPrefix`: the first chord starts Herdr sequences (the prefix); Herdr takes it the same way.
/// - `.chatAction`: another chat action binds the same sequence, or a sequence that one of the two starts.
///   `takesIt`: the other action receives the key: for the same sequence the action first in `ChatKeyAction.allCases`
///   order, for a sequence that starts the other the longer one (`ChordSequenceMatcher` waits for the next chord).
/// - Conflicts come in that order: Herdr first, then chat actions in `ChatKeyAction.allCases` order.
public enum ChatKeyConflict: Sendable, Hashable {
    case herdr(ShortcutTarget)
    case window(String)
    case herdrPrefix
    case chatAction(ChatKeyAction, takesIt: Bool)

    public static func conflicts(
        of sequence: [KeyChord], for action: ChatKeyAction, in keymap: ChatKeymap, bindings: ShellKeyBindings
    ) -> [ChatKeyConflict] {
        let sequence = sequence.map(\.normalized)
        guard let first = sequence.first else { return [] }
        var result: [ChatKeyConflict] = []
        if let binding = bindings.window?.first(where: { $0.sequence.first == first }) {
            result.append(binding.sequence.count > 1 ? .herdrPrefix : .window(binding.title))
        } else {
            for textInputFocused in [true, false] {
                var matcher = bindings.matcher()
                switch matcher.handle(first, textInputFocused: textInputFocused) {
                case let .matched(shortcut): result.append(.herdr(shortcut.target))
                case .pending: result.append(.herdrPrefix)
                case .cancelled, .unmatched: continue
                }
                break
            }
        }
        let order = ChatKeyAction.allCases
        for other in order where other != action {
            for bound in keymap.sequences(for: other) {
                let takesIt: Bool
                if bound == sequence {
                    takesIt = order.firstIndex(of: other)! < order.firstIndex(of: action)!
                } else if bound.starts(with: sequence) {
                    takesIt = true
                } else if sequence.starts(with: bound) {
                    takesIt = false
                } else {
                    continue
                }
                result.append(.chatAction(other, takesIt: takesIt))
                break
            }
        }
        return result
    }

    /// Warning for Settings, naming `sequence` in menu notation.
    public func message(for sequence: [KeyChord]) -> String {
        let keys = sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", ")
        switch self {
        case let .window(title): return "\(keys) runs \(title)."
        case let .herdr(target): return "\(keys) runs the Herdr shortcut \(target.title); Herdr takes it."
        case .herdrPrefix: return "\(keys) starts Herdr shortcuts; Herdr takes it."
        case let .chatAction(other, takesIt):
            return "\(keys) also binds \(other.title)" + (takesIt ? ", which takes it." : "; this action takes it.")
        }
    }
}
