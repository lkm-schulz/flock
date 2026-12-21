import Foundation

/// A Claude Code keybinding context (`Global`, `Chat`, `Task`, ...); unknown contexts are kept as written.
public struct ClaudeKeyContext: RawRepresentable, Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let global = ClaudeKeyContext(rawValue: "Global")
    public static let chat = ClaudeKeyContext(rawValue: "Chat")
    /// Active while a foreground task (a running Bash command or agent) runs.
    public static let task = ClaudeKeyContext(rawValue: "Task")
    /// Active while the message list scrolls (`scroll:*`).
    public static let scroll = ClaudeKeyContext(rawValue: "Scroll")

    public var description: String { rawValue }
}

/// A Claude Code keybinding action (`chat:modelPicker`, `command:compact`); unknown actions are kept as written.
public struct ClaudeKeyAction: RawRepresentable, Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let interrupt = Self(rawValue: "app:interrupt")
    public static let exit = Self(rawValue: "app:exit")
    public static let toggleTodos = Self(rawValue: "app:toggleTodos")
    public static let toggleTranscript = Self(rawValue: "app:toggleTranscript")
    public static let historySearch = Self(rawValue: "history:search")
    public static let historyPrevious = Self(rawValue: "history:previous")
    public static let historyNext = Self(rawValue: "history:next")
    public static let cancel = Self(rawValue: "chat:cancel")
    public static let clearInput = Self(rawValue: "chat:clearInput")
    public static let clearScreen = Self(rawValue: "chat:clearScreen")
    public static let killAgents = Self(rawValue: "chat:killAgents")
    public static let cycleMode = Self(rawValue: "chat:cycleMode")
    public static let modelPicker = Self(rawValue: "chat:modelPicker")
    public static let fastMode = Self(rawValue: "chat:fastMode")
    public static let thinkingToggle = Self(rawValue: "chat:thinkingToggle")
    public static let submit = Self(rawValue: "chat:submit")
    public static let queueSubmit = Self(rawValue: "chat:queueSubmit")
    public static let sendNow = Self(rawValue: "chat:sendNow")
    public static let newline = Self(rawValue: "chat:newline")
    public static let undo = Self(rawValue: "chat:undo")
    public static let externalEditor = Self(rawValue: "chat:externalEditor")
    public static let stash = Self(rawValue: "chat:stash")
    public static let imagePaste = Self(rawValue: "chat:imagePaste")
    public static let taskBackground = Self(rawValue: "task:background")

    /// `command:<name>` runs the slash command `/<name>`.
    public static func command(_ name: String) -> Self { Self(rawValue: "command:\(name)") }

    /// The slash command name of a `command:<name>` action, nil for other actions.
    public var commandName: String? {
        rawValue.hasPrefix("command:") ? String(rawValue.dropFirst("command:".count)) : nil
    }

    public var description: String { rawValue }
}

/// One key sequence bound to an action in a context.
public struct ClaudeKeyBinding: Sendable, Hashable, Codable {
    public var context: ClaudeKeyContext
    /// Normalized chords; more than one for a chord sequence (`ctrl+x ctrl+e`).
    public var sequence: [KeyChord]
    public var action: ClaudeKeyAction

    public init(context: ClaudeKeyContext, sequence: [KeyChord], action: ClaudeKeyAction) {
        self.context = context
        self.sequence = sequence.map(\.normalized)
        self.action = action
    }
}

/// Resolved Claude Code key bindings: `defaults` merged with `~/.claude/keybindings.json`.
/// Parsing and merge rules: `ClaudeKeymap(json:keepingOnSyntaxError:)`.
public struct ClaudeKeymap: Sendable, Hashable, Codable {
    /// Seconds Claude Code waits for the next keystroke of a chord sequence.
    public static let chordTimeout: Duration = .seconds(3)

    /// Bindings per context in definition order: defaults first, user additions after them.
    public var bindings: [ClaudeKeyBinding]
    /// Problems with the user file, in the order found.
    public var issues: [KeymapDiagnostic]

    public init(bindings: [ClaudeKeyBinding] = [], issues: [KeymapDiagnostic] = []) {
        self.bindings = bindings
        self.issues = issues
    }

    /// The first issue of severity `.error`: the file was not applied.
    public var error: KeymapDiagnostic? { issues.first { $0.severity == .error } }

    /// Every sequence bound to `action` in `contexts`, contexts in the given order.
    public func sequences(for action: ClaudeKeyAction, in contexts: [ClaudeKeyContext]) -> [[KeyChord]] {
        contexts.flatMap { context in
            bindings.filter { $0.context == context && $0.action == action }.map(\.sequence)
        }
    }

    /// A matcher over the bindings of `contexts`, most specific context first: a sequence bound in an earlier context
    /// shadows the same sequence in a later one, as in Claude Code (`Chat` before `Global`). Uses `chordTimeout`.
    public func matcher(contexts: [ClaudeKeyContext]) -> ChordSequenceMatcher<ClaudeKeyAction> {
        let ordered = contexts.flatMap { context in bindings.filter { $0.context == context } }
        return ChordSequenceMatcher(ordered.map { ($0.sequence, $0.action) }, timeout: Self.chordTimeout)
    }
}

extension ClaudeKeymap {
    /// Parses the contents of `keybindings.json` and merges its blocks over `defaults`.
    ///
    /// Merge rules:
    /// - Each block `{"context": ..., "bindings": {"<keystrokes>": "<action>" | null}}` applies to its context.
    /// - A sequence bound in a context replaces the binding of the same sequence in that context, or is added after
    ///   the existing bindings. Other sequences of the action stay bound.
    /// - `null` unbinds the sequence in that context.
    /// - A broken entry (unknown key name, reserved key, action without a namespace, value neither string nor null)
    ///   is skipped with a `.warning`; the default stays. Mouse wheel keys are skipped silently, since a key press
    ///   cannot produce them.
    /// - Invalid JSON or a root without a `bindings` array applies nothing: the result is `fallback` with one `.error`
    ///   issue in place of its own. Pass the last keymap that parsed.
    public init(json: String, keepingOnSyntaxError fallback: ClaudeKeymap = .defaults) {
        self = ClaudeKeymapParser.parse(json, over: .defaults, checkReserved: true, keepingOnSyntaxError: fallback)
    }

    /// Parses one keystroke sequence in Claude Code syntax (`ctrl+x ctrl+e`, `meta+p`, `escape`); nil when a token is
    /// unknown. Modifier aliases: `control`, `opt`/`option`/`meta` (alt), `command`/`super`/`win` (cmd); key
    /// aliases `escape`, `return`. Case-insensitive.
    public static func parseKeystrokes(_ text: String) -> [KeyChord]? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        var sequence: [KeyChord] = []
        for part in parts {
            guard let chord = parseKeystroke(String(part)) else { return nil }
            sequence.append(chord)
        }
        return sequence
    }

    private static func parseKeystroke(_ text: String) -> KeyChord? {
        var tokens = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // `ctrl++` binds the plus key: the split leaves two empty tokens at the end.
        if tokens.count >= 2, tokens.suffix(2) == ["", ""] { tokens.removeLast(2); tokens.append("+") }
        guard let last = tokens.popLast() else { return nil }
        let keyToken = ["escape": "esc", "return": "enter"][last] ?? last
        guard let key = KeyChord.key(keyToken) else { return nil }
        var modifiers: KeyChord.Modifiers = []
        for token in tokens {
            switch token {
            case "ctrl", "control": modifiers.insert(.ctrl)
            case "shift": modifiers.insert(.shift)
            case "alt", "opt", "option", "meta": modifiers.insert(.alt)
            case "cmd", "command", "super", "win": modifiers.insert(.cmd)
            default: return nil
            }
        }
        return KeyChord(key, modifiers: modifiers)
    }

    /// Chords Claude Code does not let users rebind: Ctrl+C, Ctrl+D, and the terminal synonyms Ctrl+M (Enter),
    /// Ctrl+[ (Escape), Ctrl+I (Tab), Ctrl+H (Backspace).
    public static let reserved: Set<KeyChord> = Set("cdm[ih".map { KeyChord(.character($0), modifiers: .ctrl) })
}

/// `keybindings.json` parser; see `ClaudeKeymap(json:keepingOnSyntaxError:)` for the rules.
enum ClaudeKeymapParser {
    static func parse(
        _ json: String, over base: ClaudeKeymap, checkReserved: Bool, keepingOnSyntaxError fallback: ClaudeKeymap
    ) -> ClaudeKeymap {
        let blocks: [Any]
        do {
            let root = try JSONSerialization.jsonObject(with: Data(json.utf8))
            guard let list = (root as? [String: Any])?["bindings"] as? [Any] else {
                return failed(fallback, "keybindings.json not applied: no \"bindings\" array at the top level")
            }
            blocks = list
        } catch {
            return failed(fallback, "keybindings.json not applied: invalid JSON (\(error.localizedDescription))")
        }

        var keymap = base
        keymap.issues = []
        for (index, block) in blocks.enumerated() {
            guard let block = block as? [String: Any], let context = block["context"] as? String,
                  let entries = block["bindings"] as? [String: Any]
            else {
                keymap.issues.append(KeymapDiagnostic(
                    .warning, "keybindings.json block \(index + 1) skipped: needs \"context\" and \"bindings\""
                ))
                continue
            }
            // Sorted for stable order and diagnostics; JSON objects have no key order.
            for keystrokes in entries.keys.sorted() {
                apply(keystrokes, entries[keystrokes], in: ClaudeKeyContext(rawValue: context),
                      checkReserved: checkReserved, to: &keymap)
            }
        }
        return keymap
    }

    private static func apply(
        _ keystrokes: String, _ value: Any?, in context: ClaudeKeyContext, checkReserved: Bool,
        to keymap: inout ClaudeKeymap
    ) {
        let lowered = keystrokes.lowercased()
        if lowered.contains("wheelup") || lowered.contains("wheeldown") { return }
        let label = "\(context) \"\(keystrokes)\""
        guard let sequence = ClaudeKeymap.parseKeystrokes(keystrokes)?.map(\.normalized) else {
            keymap.issues.append(KeymapDiagnostic(.warning, "\(label) skipped: unknown key"))
            return
        }
        if checkReserved, sequence.count == 1, ClaudeKeymap.reserved.contains(sequence[0]) {
            keymap.issues.append(KeymapDiagnostic(.warning, "\(label) skipped: reserved key"))
            return
        }
        let existing = keymap.bindings.firstIndex { $0.context == context && $0.sequence == sequence }
        switch value {
        case is NSNull:
            if let existing { keymap.bindings.remove(at: existing) }
        case let name as String where name.contains(":"):
            let binding = ClaudeKeyBinding(context: context, sequence: sequence, action: ClaudeKeyAction(rawValue: name))
            if let existing { keymap.bindings[existing] = binding } else { keymap.bindings.append(binding) }
        default:
            keymap.issues.append(KeymapDiagnostic(.warning, "\(label) skipped: value must be \"namespace:action\" or null"))
        }
    }

    private static func failed(_ fallback: ClaudeKeymap, _ message: String) -> ClaudeKeymap {
        var kept = fallback
        kept.issues = [KeymapDiagnostic(.error, message)]
        return kept
    }
}

/// Current Claude Code keymap with live updates.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `keymaps()` returns a new stream per call. The first element is the current keymap; later elements follow
///   changes of the file, each a complete `ClaudeKeymap`. Elements repeat only on change.
/// - Parse problems do not fail the stream: they appear in `ClaudeKeymap.issues` (rules:
///   `ClaudeKeymap(json:keepingOnSyntaxError:)`). Invalid JSON keeps the last keymap that parsed, or the defaults
///   before any did.
/// - The stream fails only when the file exists and cannot be read (`KeymapError.io`).
/// - Runs until the consumer cancels.
public protocol ClaudeKeymapSource: Sendable {
    func keymaps() -> AsyncThrowingStream<ClaudeKeymap, Error>
}

/// `ClaudeKeymapSource` over `~/.claude/keybindings.json` (Claude Code reloads the same file live).
/// A missing file yields `ClaudeKeymap.defaults`. Watching: as `FileKeymapSource`.
public struct FileClaudeKeymapSource: ClaudeKeymapSource {
    public let fileURL: URL

    public init(
        fileURL: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/keybindings.json")
    ) {
        self.fileURL = fileURL
    }

    public func keymaps() -> AsyncThrowingStream<ClaudeKeymap, Error> {
        let url = fileURL
        return watchedFileStream(url: url, initial: ClaudeKeymap.defaults) { lastValid in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return (ClaudeKeymap.defaults, valid: ClaudeKeymap.defaults)
            } catch {
                throw KeymapError.io(path: url.path, reason: error.localizedDescription)
            }
            let keymap = ClaudeKeymap(json: String(decoding: data, as: UTF8.self), keepingOnSyntaxError: lastValid)
            return (keymap, valid: keymap.error == nil ? keymap : nil)
        }
    }
}
