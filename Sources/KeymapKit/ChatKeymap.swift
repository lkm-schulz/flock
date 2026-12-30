import FileStoreKit
import Foundation

/// A key action the app owns in every agent chat: transcript scrolling, interrupt, exit and send now.
/// Raw values name the action in the chat keymap file.
public enum ChatKeyAction: String, CaseIterable, Sendable, Hashable, Codable {
    case lineUp = "scroll:lineUp"
    case lineDown = "scroll:lineDown"
    case halfPageUp = "scroll:halfPageUp"
    case halfPageDown = "scroll:halfPageDown"
    case pageUp = "scroll:pageUp"
    case pageDown = "scroll:pageDown"
    case top = "scroll:top"
    case bottom = "scroll:bottom"
    /// Stops the running turn, clears the draft, or sends Ctrl+C to the agent terminal.
    case interrupt = "chat:interrupt"
    /// Sends Ctrl+D to the agent terminal with an empty draft.
    case exit = "chat:exit"
    /// Sends the queued prompts and the draft right away, as Claude Code `chat:sendNow` does.
    case sendNow = "chat:sendNow"

    public var title: String {
        switch self {
        case .lineUp: "Scroll Up One Line"
        case .lineDown: "Scroll Down One Line"
        case .halfPageUp: "Scroll Up Half a Page"
        case .halfPageDown: "Scroll Down Half a Page"
        case .pageUp: "Scroll Up One Page"
        case .pageDown: "Scroll Down One Page"
        case .top: "Scroll to Top"
        case .bottom: "Scroll to Bottom"
        case .interrupt: "Interrupt"
        case .exit: "Exit Agent"
        case .sendNow: "Send Now"
        }
    }
}

/// Key bindings of the chat actions, resolved from the chat keymap file. Pure value.
///
/// File format (`chat-keys.json`): `{"bindings": {"<action>": ["<keystrokes>", ...]}}`, action names as
/// `ChatKeyAction` raw values, keystrokes in Claude Code syntax (`alt+k`, `ctrl+x ctrl+e`, `pageup`;
/// `ClaudeKeymap.parseKeystrokes`).
///
/// Resolution rules of `init(file:)`:
/// - An action the file omits keeps its `defaults` bindings; a listed action gets exactly the listed sequences, so `[]`
///   unbinds it.
/// - An unknown action name or keystroke text is skipped with a `.warning`; the rest of the file applies.
/// - A sequence bound to two actions stays with the action first in `ChatKeyAction.allCases` order (`routing`); Settings
///   shows the overlap per binding (`ChatKeyConflict`) instead of an issue.
public struct ChatKeymap: Sendable, Hashable {
    /// Sequences per action, normalized; actions without sequences are absent.
    public private(set) var bindings: [ChatKeyAction: [[KeyChord]]]
    /// Problems with the file, in the order found.
    public var issues: [KeymapDiagnostic]

    public init(bindings: [ChatKeyAction: [[KeyChord]]] = [:], issues: [KeymapDiagnostic] = []) {
        self.bindings = [:]
        self.issues = issues
        for action in ChatKeyAction.allCases { set(bindings[action] ?? [], for: action) }
    }

    /// Claude Code defaults of the actions (`Scroll` context, `app:interrupt`, `app:exit`, `chat:sendNow`); line and
    /// half-page scrolling are unbound there, as in Claude Code. Send now keeps Ctrl+Enter only: its other Claude Code
    /// default, Ctrl+X Ctrl+S, serves terminals without extended keys, and a chat prefix Ctrl+X would shadow the agent
    /// chords that start with it.
    public static let defaults = ChatKeymap(bindings: [
        .pageUp: [[KeyChord(.pageUp)]],
        .pageDown: [[KeyChord(.pageDown)]],
        .top: [[KeyChord(.home, modifiers: .ctrl)]],
        .bottom: [[KeyChord(.end, modifiers: .ctrl)]],
        .interrupt: [[KeyChord(.character("c"), modifiers: .ctrl)]],
        .exit: [[KeyChord(.character("d"), modifiers: .ctrl)]],
        .sendNow: [[KeyChord(.enter, modifiers: .ctrl)]],
    ])

    public init(file: ChatKeymapFile) {
        var resolved = Self.defaults.bindings
        var issues: [KeymapDiagnostic] = []
        for name in file.bindings.keys.sorted() {
            guard let action = ChatKeyAction(rawValue: name) else {
                issues.append(KeymapDiagnostic(.warning, "\"\(name)\" skipped: unknown action"))
                continue
            }
            resolved[action] = (file.bindings[name] ?? []).compactMap { text in
                guard let sequence = ClaudeKeymap.parseKeystrokes(text) else {
                    issues.append(KeymapDiagnostic(.warning, "\(name) \"\(text)\" skipped: unknown key"))
                    return nil
                }
                return sequence
            }
        }
        self.init(bindings: resolved, issues: issues)
    }

    public func sequences(for action: ChatKeyAction) -> [[KeyChord]] { bindings[action] ?? [] }

    /// Replaces the sequences of `action`; duplicates collapse, order stays.
    public mutating func set(_ sequences: [[KeyChord]], for action: ChatKeyAction) {
        var unique: [[KeyChord]] = []
        for sequence in sequences.map({ $0.map(\.normalized) }) where !sequence.isEmpty && !unique.contains(sequence) {
            unique.append(sequence)
        }
        bindings[action] = unique.isEmpty ? nil : unique
    }

    /// Bindings in routing order: actions in `ChatKeyAction.allCases` order, so the first action of a shared sequence
    /// wins (`ChordSequenceMatcher` keeps the first binding).
    public var routing: [(sequence: [KeyChord], target: ChatKeyAction)] {
        ChatKeyAction.allCases.flatMap { action in sequences(for: action).map { ($0, action) } }
    }

    /// The file that resolves to these bindings: every action listed, so the file documents the full keymap.
    public var file: ChatKeymapFile {
        ChatKeymapFile(bindings: Dictionary(uniqueKeysWithValues: ChatKeyAction.allCases.map { action in
            (action.rawValue, sequences(for: action).map(Self.text))
        }))
    }

    /// Claude Code keystroke syntax of `sequence` (`ctrl+x ctrl+e`).
    public static func text(_ sequence: [KeyChord]) -> String {
        sequence.map(\.description).joined(separator: " ")
    }

    /// Whether a chord types or edits text in the prompt, or moves its insertion point: printable keys, Space, Return,
    /// Tab, Delete, Escape, arrows, Home and End with at most Shift; arrows and Delete with Option or Command; and the
    /// Control chords of the macOS text system (`StandardKeyBinding.dict`: Ctrl+A, B, D, E, F, H, K, L, N, O, P, T, V, Y).
    /// Harness keys like these belong to pagers and menus of the terminal, not to a chat with a prompt.
    public static func editsText(_ chord: KeyChord) -> Bool {
        let chord = chord.normalized
        let modifiers = chord.modifiers.subtracting(.shift)
        switch chord.key {
        case .character, .space, .enter, .tab, .esc, .home, .end:
            if modifiers.isEmpty { return true }
        case .left, .right, .up, .down, .backspace, .delete:
            if modifiers.isEmpty || modifiers == .alt || modifiers == .cmd { return true }
        case .pageUp, .pageDown, .function:
            return false
        }
        if chord.modifiers == .ctrl, case let .character(character) = chord.key {
            return "abdefhklnoptvy".contains(character)
        }
        return false
    }

    /// `editsText` for the first chord of a sequence: a later chord follows a prefix, which types nothing.
    public static func editsText(_ sequence: [KeyChord]) -> Bool {
        sequence.first.map(editsText) ?? false
    }
}

/// Stored form of a `ChatKeymap` (format: `ChatKeymap`).
public struct ChatKeymapFile: Codable, Sendable, Hashable {
    public var bindings: [String: [String]]

    public init(bindings: [String: [String]] = [:]) {
        self.bindings = bindings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bindings = try container.decodeIfPresent([String: [String]].self, forKey: .bindings) ?? [:]
    }
}

/// Chat keymap in effect plus the problem with the stored file, if any.
public struct ChatKeymapState: Sendable, Hashable {
    /// Keymap to apply: the stored one, or while `error` is set the last one read (`ChatKeymap.defaults` before any).
    public var keymap: ChatKeymap
    /// Why the file cannot be read; shown in Settings.
    public var error: String?

    public init(keymap: ChatKeymap, error: String? = nil) {
        self.keymap = keymap
        self.error = error
    }
}

/// Persisted chat keymap with live reload.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `path` is the file the user edits, for Settings.
/// - `states()` returns a new stream per call. The first element is the current state: the stored keymap, or
///   `ChatKeymap.defaults` when no file exists. Later elements follow `save` calls and external edits; consecutive
///   elements differ. A file that cannot be read or decoded keeps the last keymap and sets `error`; entries that do
///   not resolve appear in `ChatKeymap.issues`. Never fails; runs until cancelled.
/// - `save(_:actions:)` writes the bindings of `actions` from `keymap` into the stored file and keeps every other entry,
///   also entries that do not resolve; a missing or unreadable file is replaced by `keymap.file`. Returns after every
///   live stream received the result. An unreadable file moves to a backup first. Throws `KeymapError.io`.
public protocol ChatKeymapStore: Sendable {
    var path: String { get }
    func states() -> AsyncStream<ChatKeymapState>
    func save(_ keymap: ChatKeymap, actions: [ChatKeyAction]) async throws
}

/// `ChatKeymapStore` over a JSON file (the app passes `chat-keys.json` in its support directory), on `JSONFileStore`.
public final class FileChatKeymapStore: ChatKeymapStore {
    private let file: JSONFileStore<ChatKeymapFile>

    public init(url: URL, pollInterval: Duration = .seconds(5)) {
        file = JSONFileStore(url: url, defaultValue: ChatKeymap.defaults.file, pollInterval: pollInterval)
    }

    public var path: String { file.url.path }

    public func states() -> AsyncStream<ChatKeymapState> {
        file.states { state in
            ChatKeymapState(keymap: ChatKeymap(file: state.value), error: state.error.map(Self.message))
        }
    }

    public func save(_ keymap: ChatKeymap, actions: [ChatKeyAction]) async throws {
        do {
            try await file.update { stored in
                guard var result = stored else { return keymap.file }
                for action in actions { result.bindings[action.rawValue] = keymap.sequences(for: action).map(ChatKeymap.text) }
                return result
            }
        } catch {
            throw KeymapError.io(path: file.url.path, reason: Self.message(error))
        }
    }

    private static func message(_ error: FileStoreError) -> String {
        switch error {
        case let .io(path, reason): "Cannot access \(path): \(reason)"
        case let .unreadable(path, reason, backupPath):
            "Cannot read \(path): \(reason). Chat keys keep their previous bindings; saving moves the file to \(backupPath)."
        }
    }
}
