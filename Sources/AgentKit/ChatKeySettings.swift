import Foundation
import KeymapKit

/// The key settings of one harness (the agent terminal app) that match chat actions, for "Import from" and "Write to"
/// in Settings.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; `read` and `write` do file I/O, call them off the main actor.
/// - `actions` lists the chat actions the harness config can bind, in `ChatKeyAction.allCases` order; never empty (a
///   harness without such settings provides no `ChatKeySettings`).
/// - `read()` returns the sequences the harness applies for each of `actions`: its defaults merged with its config file,
///   every action present (an empty list for an unbound action). A missing file yields the defaults. Throws
///   `AgentError.rejected` with the path and reason when the file cannot be read or parsed.
/// - `write(_:)` makes the harness apply exactly the given sequences for each action in the dictionary, changing only
///   the matching entries of the config file and keeping other entries, comments and formatting where the format
///   allows (`ConfigFile` rules: atomic replace, one backup). Actions absent from the dictionary stay as they are.
///   Sequences the harness cannot express (`canExpress`) must not be passed. Returns whether the file changed. Throws
///   `AgentError.rejected` with the path and reason.
public protocol ChatKeySettings: Sendable {
    /// Config file as the user knows it (`~/.claude/keybindings.json`).
    var configPath: String { get }
    var actions: [ChatKeyAction] { get }
    /// Whether the config syntax of the harness can bind `sequence` (sequence length, keys, modifiers).
    func canExpress(_ sequence: [KeyChord]) -> Bool
    func read() throws -> [ChatKeyAction: [[KeyChord]]]
    @discardableResult func write(_ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> Bool
}

/// Import and export rules between the chat keymap and the key settings of a harness. Pure.
///
/// Contract:
/// - `imported(_:into:actions:)`: the chat keymap with the bindings of `actions` replaced by the harness sequences,
///   minus sequences that edit text (`ChatKeymap.editsText`), which belong to pagers and menus of the terminal; those
///   are listed in `skipped`. Other actions keep their bindings.
/// - `exported(_:over:actions:canExpress:)`: per action, the chat sequences the harness can express, followed by the
///   current harness sequences that edit text, so a write keeps the keys an import skips and an import after a write
///   gives the same chat keymap. Chat sequences the harness cannot express are listed in `skipped`.
public enum ChatKeySync {
    public struct Skipped: Sendable, Hashable {
        public var action: ChatKeyAction
        public var sequence: [KeyChord]

        public init(action: ChatKeyAction, sequence: [KeyChord]) {
            self.action = action
            self.sequence = sequence
        }
    }

    public static func imported(
        _ harness: [ChatKeyAction: [[KeyChord]]], into keymap: ChatKeymap, actions: [ChatKeyAction]
    ) -> (keymap: ChatKeymap, skipped: [Skipped]) {
        var result = keymap
        var skipped: [Skipped] = []
        for action in actions {
            let sequences = harness[action] ?? []
            for sequence in sequences where ChatKeymap.editsText(sequence) {
                skipped.append(Skipped(action: action, sequence: sequence))
            }
            result.set(sequences.filter { !ChatKeymap.editsText($0) }, for: action)
        }
        return (result, skipped)
    }

    public static func exported(
        _ keymap: ChatKeymap, over harness: [ChatKeyAction: [[KeyChord]]], actions: [ChatKeyAction],
        canExpress: ([KeyChord]) -> Bool
    ) -> (bindings: [ChatKeyAction: [[KeyChord]]], skipped: [Skipped]) {
        var bindings: [ChatKeyAction: [[KeyChord]]] = [:]
        var skipped: [Skipped] = []
        for action in actions {
            var sequences: [[KeyChord]] = []
            for sequence in keymap.sequences(for: action) {
                if canExpress(sequence) {
                    sequences.append(sequence)
                } else {
                    skipped.append(Skipped(action: action, sequence: sequence))
                }
            }
            for sequence in harness[action] ?? [] where ChatKeymap.editsText(sequence) && !sequences.contains(sequence) {
                sequences.append(sequence)
            }
            bindings[action] = sequences
        }
        return (bindings, skipped)
    }
}

/// Exit sequence of the agent terminal: the keys that quit the agent while idle with an empty prompt. The chat holds
/// the first Ctrl+C or Ctrl+D itself (`ExitKeyPress`) and sends the sequence on the second press, back to back, so
/// every agent quits on the same double press in the app.
public struct TerminalExitKeys: Sendable, Hashable {
    /// Presses of Ctrl+C that quit the agent.
    public var interruptPresses: Int
    /// Presses of Ctrl+D that quit the agent.
    public var exitPresses: Int

    public init(interruptPresses: Int, exitPresses: Int) {
        self.interruptPresses = max(1, interruptPresses)
        self.exitPresses = max(1, exitPresses)
    }
}

extension AgentKeyAction {
    /// The chat action as the chat runs it.
    public init(chat action: ChatKeyAction) {
        switch action {
        case .lineUp: self = .scroll(.lineUp)
        case .lineDown: self = .scroll(.lineDown)
        case .halfPageUp: self = .scroll(.halfPageUp)
        case .halfPageDown: self = .scroll(.halfPageDown)
        case .pageUp: self = .scroll(.pageUp)
        case .pageDown: self = .scroll(.pageDown)
        case .top: self = .scroll(.top)
        case .bottom: self = .scroll(.bottom)
        case .interrupt: self = .interrupt
        case .exit: self = .exit
        case .sendNow: self = .sendNow
        }
    }
}
