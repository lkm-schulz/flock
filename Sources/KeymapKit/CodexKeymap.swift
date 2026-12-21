import Foundation
import TOMLDecoder

/// One key sequence bound to a Codex TUI action.
public struct CodexKeyBinding: Sendable, Hashable {
    /// `[tui.keymap.<context>]` table of the action (`global`, `chat`, `composer`, `editor`).
    public var context: String
    /// Action as `config.toml` names it (`open_external_editor`).
    public var action: String
    /// Normalized chords; two for a chord (`ctrl-x ctrl-s`) or a leader binding (`leader c`).
    public var sequence: [KeyChord]

    public init(context: String, action: String, sequence: [KeyChord]) {
        self.context = context
        self.action = action
        self.sequence = sequence.map(\.normalized)
    }

    /// Context and action as Codex names them in keymap errors (`chat.interrupt_turn`).
    public var name: String { "\(context).\(action)" }
}

/// Resolved Codex TUI key bindings of the contexts a chat split mirrors: the `[tui.keymap]` tables of
/// `$CODEX_HOME/config.toml` merged over `defaults`. Parsing and merge rules: `CodexKeymap(configTOML:keepingOnSyntaxError:)`.
public struct CodexKeymap: Sendable, Hashable {
    /// Time Codex waits for the second stroke of a chord (`KEY_CHORD_TIMEOUT`).
    public static let chordTimeout: Duration = .seconds(1)

    /// Contexts whose bindings `bindings` lists: the main conversation surface of the TUI.
    public static let listedContexts = ["global", "chat", "composer", "editor"]

    /// Leader keys (`global.leader`) that `leader <key>` bindings start with.
    public var leader: [KeyChord]
    /// Bindings of `listedContexts`, contexts and actions in Codex order, sequences in config order.
    public var bindings: [CodexKeyBinding]
    /// Problems with the config, in the order found.
    public var issues: [KeymapDiagnostic]

    public init(leader: [KeyChord] = [], bindings: [CodexKeyBinding] = [], issues: [KeymapDiagnostic] = []) {
        self.leader = leader
        self.bindings = bindings
        self.issues = issues
    }

    /// The first issue of severity `.error`: the config was not applied.
    public var error: KeymapDiagnostic? { issues.first { $0.severity == .error } }

    /// Sequences bound to `action` in `context`, in config order.
    public func sequences(context: String, action: String) -> [[KeyChord]] {
        bindings.filter { $0.context == context && $0.action == action }.map(\.sequence)
    }

    /// Built-in bindings of Codex `defaultsCodexVersion` (`defaultsTOML`).
    public static let defaults: CodexKeymap = {
        let keymap = CodexKeymapParser.parse("", keepingOnSyntaxError: CodexKeymap())
        assert(keymap.issues.isEmpty, "Codex defaults do not resolve: \(keymap.issues)")
        return keymap
    }()

    /// Fixed TUI bindings that `[tui.keymap]` cannot take in the main contexts (`MAIN_RESERVED_BINDINGS` in
    /// `codex-rs/tui/src/keymap.rs`), with their Codex names.
    public static let reserved: [(chord: KeyChord, name: String)] = [
        (KeyChord(.character("c"), modifiers: .ctrl), "fixed.interrupt_or_quit"),
        (KeyChord(.character("d"), modifiers: .ctrl), "fixed.quit"),
        (KeyChord(.character("v"), modifiers: .ctrl), "fixed.paste_image"),
        (KeyChord(.character("v"), modifiers: [.ctrl, .alt]), "fixed.paste_image"),
        (KeyChord(.tab, modifiers: .shift), "fixed.cycle_collaboration_mode"),
        (KeyChord(.esc), "fixed.backtrack"),
        (KeyChord(.left, modifiers: .alt), "fixed.previous_agent"),
        (KeyChord(.right, modifiers: .alt), "fixed.next_agent"),
        (KeyChord(.character("/")), "fixed.slash_command"),
        (KeyChord(.character("!")), "fixed.shell_command"),
        (KeyChord(.character("@")), "fixed.file_paths"),
        (KeyChord(.character("$")), "fixed.connector_mentions"),
    ]
}

extension CodexKeymap {
    /// Parses the contents of `config.toml` and merges its `[tui.keymap.<context>]` tables over `defaults`.
    ///
    /// Merge rules (Codex 0.177.4, `codex-rs/tui/src/keymap.rs`):
    /// - A value is a key spec or an array of them; an array lists alternatives, `[]` unbinds the action. A configured
    ///   action replaces every default of the action. Specs use Codex syntax (`chord(_:)`): at most two strokes
    ///   (`ctrl-x ctrl-s`), or `leader <key>`, which expands to each leader key followed by the key.
    /// - `composer.submit`, `composer.queue` and `composer.toggle_shortcuts` fall back to the `global` action of the
    ///   same name before the default.
    /// - `global.leader` takes single strokes; default Ctrl+X, dropped when a configured spec uses Ctrl+X itself.
    /// - The defaults of `chat.toggle_voice`, `chat.toggle_voice_mute`, `global.focus_activity` and
    ///   `global.toggle_side_conversation` yield to configured bindings of the same sequence.
    /// - Codex refuses to start on the following; here each is a `.warning` and the rest applies: unknown context or
    ///   action, a value that is not a spec or array of specs, an invalid spec (the action keeps its default), a
    ///   reserved key (`reserved`) bound in `global`, `chat` or `composer` (Esc stays allowed for `chat.interrupt_turn`;
    ///   the sequence is dropped), a sequence of `global`, `chat` or `composer` shared with another action of those
    ///   contexts, or starting a chord of one, with a configured binding on either side (both stay bound).
    /// - Every context is checked; `bindings` lists `listedContexts` only.
    /// - A TOML syntax error applies nothing: the result is `fallback` with one `.error` issue in place of its own.
    ///   Pass the last keymap that parsed.
    public init(configTOML: String, keepingOnSyntaxError fallback: CodexKeymap = .defaults) {
        self = CodexKeymapParser.parse(configTOML, keepingOnSyntaxError: fallback)
    }

    /// The chord of one Codex key stroke (`ctrl-alt-page-up`, `shift-?`, `f6`); nil for an unknown key name, a repeated
    /// modifier or a modifier after the key. Case-insensitive. Modifier aliases `control`, `option`, `cmd`, `command`
    /// (`super` is Command); key aliases `escape`, `return`, `spacebar`, `pgup`, `pageup`, `pgdn`, `pagedown`, `del`.
    public static func chord(_ stroke: String) -> KeyChord? {
        let segments = stroke.trimmingCharacters(in: .whitespaces).lowercased().split(separator: "-").map(String.init)
        var modifiers: KeyChord.Modifiers = []
        var keySegments: [String] = []
        for segment in segments {
            let modifier: KeyChord.Modifiers? = switch segment {
            case "ctrl", "control": .ctrl
            case "alt", "option": .alt
            case "shift": .shift
            case "super", "cmd", "command": .cmd
            default: nil
            }
            if keySegments.isEmpty, let modifier {
                guard !modifiers.contains(modifier) else { return nil }
                modifiers.insert(modifier)
            } else if modifier != nil {
                return nil
            } else {
                keySegments.append(segment)
            }
        }
        guard let key = key(keySegments.joined(separator: "-")) else { return nil }
        return KeyChord(key, modifiers: modifiers)
    }

    private static func key(_ name: String) -> KeyChord.Key? {
        switch name {
        case "enter", "return": return .enter
        case "tab": return .tab
        case "backspace": return .backspace
        case "esc", "escape": return .esc
        case "delete", "del": return .delete
        case "up": return .up
        case "down": return .down
        case "left": return .left
        case "right": return .right
        case "home": return .home
        case "end": return .end
        case "page-up", "pageup", "pgup": return .pageUp
        case "page-down", "pagedown", "pgdn": return .pageDown
        case "space", "spacebar": return .space
        case "minus": return .character("-")
        default:
            // Codex `KeybindingSpec::is_literal_character`: one visible character other than `-`.
            if name.count == 1, let character = name.first, character != "-", !character.isWhitespace,
               !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                return .character(character)
            }
            if name.hasPrefix("f"), let number = Int(name.dropFirst()), (1...24).contains(number) { return .function(number) }
            return nil
        }
    }

    /// Codex syntax of a chord (`ctrl-alt-page-up`), modifiers in Codex order; nil when Codex has no name for the key.
    public static func keyText(_ chord: KeyChord) -> String? {
        let chord = chord.normalized
        let name: String
        switch chord.key {
        case .enter: name = "enter"
        case .tab: name = "tab"
        case .esc: name = "esc"
        case .space: name = "space"
        case .backspace: name = "backspace"
        case .delete: name = "delete"
        case .left: name = "left"
        case .right: name = "right"
        case .up: name = "up"
        case .down: name = "down"
        case .pageUp: name = "page-up"
        case .pageDown: name = "page-down"
        case .home: name = "home"
        case .end: name = "end"
        case let .function(number):
            guard (1...24).contains(number) else { return nil }
            name = "f\(number)"
        case let .character(character):
            if character == "-" {
                name = "minus"
            } else if let ascii = character.asciiValue, ascii > 0x20, ascii != 0x7f, !character.isUppercase {
                name = String(character)
            } else {
                return nil
            }
        }
        let modifiers: [(KeyChord.Modifiers, String)] = [(.ctrl, "ctrl"), (.alt, "alt"), (.shift, "shift"), (.cmd, "super")]
        return (modifiers.filter { chord.modifiers.contains($0.0) }.map(\.1) + [name]).joined(separator: "-")
    }
}

/// `[tui.keymap]` parser; see `CodexKeymap(configTOML:keepingOnSyntaxError:)` for the rules.
enum CodexKeymapParser {
    /// A key spec: plain strokes, or a completion after the leader.
    enum Spec: Hashable {
        case strokes([KeyChord])
        case leader(KeyChord)
    }

    /// Configured specs per context and action; `[]` unbinds.
    typealias Specs = [String: [String: [Spec]]]

    static let globalFallback: Set<String> = ["submit", "queue", "toggle_shortcuts"]
    static let yieldingDefaults: Set<String> = [
        "chat.toggle_voice", "chat.toggle_voice_mute", "global.focus_activity", "global.toggle_side_conversation",
    ]
    static let mainContexts: Set<String> = ["global", "chat", "composer"]
    static let defaultLeader = KeyChord(.character("x"), modifiers: .ctrl)

    static let defaultSpecs: Specs = {
        var issues: [KeymapDiagnostic] = []
        let specs = (try? TOMLTable(source: CodexKeymap.defaultsTOML)).map { collect($0, issues: &issues) } ?? [:]
        assert(issues.isEmpty && !specs.isEmpty, "Codex defaults do not parse: \(issues)")
        return specs
    }()

    static func parse(_ source: String, keepingOnSyntaxError fallback: CodexKeymap) -> CodexKeymap {
        var issues: [KeymapDiagnostic] = []
        let configured: Specs
        do {
            configured = collect(try TOMLTable(source: source), issues: &issues)
        } catch {
            var kept = fallback
            kept.issues = [KeymapDiagnostic(.error, "config.toml not applied: \(error)")]
            return kept
        }
        return resolve(configured, issues: issues)
    }

    /// Specs of the `[tui.keymap]` tables in `root`; problems go to `issues`.
    static func collect(_ root: TOMLTable, issues: inout [KeymapDiagnostic]) -> Specs {
        guard root.contains(key: "tui") else { return [:] }
        guard let tui = try? root.table(forKey: "tui") else {
            issues.append(KeymapDiagnostic(.warning, "tui: expected a table"))
            return [:]
        }
        guard tui.contains(key: "keymap") else { return [:] }
        guard let keymap = try? tui.table(forKey: "keymap") else {
            issues.append(KeymapDiagnostic(.warning, "tui.keymap: expected a table"))
            return [:]
        }
        var specs: Specs = [:]
        // Sorted for stable diagnostics; TOMLTable key order is not part of its API.
        for context in keymap.keys.sorted() {
            let label = "tui.keymap.\(context)"
            guard let actions = CodexKeymap.catalog.first(where: { $0.context == context })?.actions else {
                issues.append(KeymapDiagnostic(.warning, "\(label): unknown context"))
                continue
            }
            guard let table = try? keymap.table(forKey: context) else {
                issues.append(KeymapDiagnostic(.warning, "\(label): expected a table"))
                continue
            }
            for action in table.keys.sorted() {
                guard actions.contains(action) else {
                    issues.append(KeymapDiagnostic(.warning, "\(label).\(action): unknown action"))
                    continue
                }
                do {
                    specs[context, default: [:]][action] = try strings(table, action).map(spec)
                } catch {
                    let message = (error as? ParseError)?.message ?? String(describing: error)
                    issues.append(KeymapDiagnostic(.warning, "\(label).\(action): \(message)"))
                }
            }
        }
        return specs
    }

    static func spec(_ text: String) throws -> Spec {
        let strokes = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !strokes.isEmpty else { throw ParseError("key cannot be empty") }
        guard strokes.count <= 2 else { throw ParseError("\"\(text)\": at most 2 strokes") }
        if strokes[0].lowercased() == "leader" {
            guard strokes.count == 2, let chord = CodexKeymap.chord(strokes[1]) else {
                throw ParseError("\"\(text)\": leader must be followed by one key")
            }
            return .leader(chord.normalized)
        }
        return .strokes(try strokes.map { stroke in
            guard let chord = CodexKeymap.chord(stroke) else { throw ParseError("unknown key \"\(text)\"") }
            return chord.normalized
        })
    }

    static func resolve(_ configured: Specs, issues initial: [KeymapDiagnostic]) -> CodexKeymap {
        var issues = initial
        let leader = resolveLeader(configured, issues: &issues)

        struct Entry {
            var context: String
            var action: String
            var sequences: [[KeyChord]]
            var isConfigured: Bool
            var name: String { "\(context).\(action)" }
        }
        var entries: [Entry] = []
        for context in CodexKeymap.listedContexts {
            let actions = CodexKeymap.catalog.first { $0.context == context }?.actions ?? []
            for action in actions {
                // Global entries that only feed the composer fallback and the leader bind nothing on their own.
                if context == "global", action == "leader" || globalFallback.contains(action) { continue }
                var specs = configured[context]?[action]
                if specs == nil, context == "composer", globalFallback.contains(action) { specs = configured["global"]?[action] }
                let isConfigured = specs != nil
                var sequences: [[KeyChord]] = []
                for spec in specs ?? defaultSpecs[context]?[action] ?? [] {
                    switch spec {
                    case let .strokes(chords): sequences.append(chords)
                    case let .leader(chord):
                        if leader.isEmpty {
                            issues.append(KeymapDiagnostic(.warning, "tui.keymap.\(context).\(action): leader is unbound"))
                        }
                        sequences += leader.map { [$0, chord] }
                    }
                }
                var unique: [[KeyChord]] = []
                for sequence in sequences where !unique.contains(sequence) { unique.append(sequence) }
                entries.append(Entry(context: context, action: action, sequences: unique, isConfigured: isConfigured))
            }
        }

        // Reserved keys of the main contexts.
        for index in entries.indices where entries[index].isConfigured && mainContexts.contains(entries[index].context) {
            let entry = entries[index]
            entries[index].sequences = entry.sequences.filter { sequence in
                guard sequence.count == 1, let fixed = CodexKeymap.reserved.first(where: { $0.chord == sequence[0] }) else {
                    return true
                }
                if entry.name == "chat.interrupt_turn", fixed.chord == KeyChord(.esc) { return true }
                issues.append(KeymapDiagnostic(
                    .warning, "tui.keymap.\(entry.name): \(label(sequence)) is reserved for \(fixed.name)"
                ))
                return false
            }
        }

        // Defaults that yield to configured bindings.
        let configuredSequences = Set(entries.filter(\.isConfigured).flatMap(\.sequences))
        for index in entries.indices where !entries[index].isConfigured && yieldingDefaults.contains(entries[index].name) {
            entries[index].sequences.removeAll { configuredSequences.contains($0) }
        }

        // Conflicts within the main contexts.
        let main = entries.filter { mainContexts.contains($0.context) }
        for (i, first) in main.enumerated() {
            for second in main[(i + 1)...] where first.isConfigured || second.isConfigured {
                for a in first.sequences {
                    for b in second.sequences where a.starts(with: b) || b.starts(with: a) {
                        issues.append(KeymapDiagnostic(
                            .warning, "tui.keymap.\(first.name): \(label(a)) conflicts with \(label(b)) of tui.keymap.\(second.name)"
                        ))
                    }
                }
            }
        }

        let bindings = entries.flatMap { entry in
            entry.sequences.map { CodexKeyBinding(context: entry.context, action: entry.action, sequence: $0) }
        }
        return CodexKeymap(leader: leader, bindings: bindings, issues: issues)
    }

    private static func resolveLeader(_ configured: Specs, issues: inout [KeymapDiagnostic]) -> [KeyChord] {
        guard let specs = configured["global"]?["leader"] else {
            let usesDefault = configured.values.contains { actions in
                actions.values.contains { specs in
                    specs.contains { spec in
                        if case let .strokes(chords) = spec { chords.first == defaultLeader } else { false }
                    }
                }
            }
            return usesDefault ? [] : [defaultLeader]
        }
        var leader: [KeyChord] = []
        for spec in specs {
            guard case let .strokes(chords) = spec, chords.count == 1 else {
                issues.append(KeymapDiagnostic(.warning, "tui.keymap.global.leader: use a single prefix key"))
                return [defaultLeader]
            }
            if !leader.contains(chords[0]) { leader.append(chords[0]) }
        }
        return leader
    }

    private static func label(_ sequence: [KeyChord]) -> String {
        "\"" + sequence.map { CodexKeymap.keyText($0) ?? $0.description }.joined(separator: " ") + "\""
    }

    /// A string or an array of strings.
    private static func strings(_ table: TOMLTable, _ key: String) throws -> [String] {
        if let single = try? table.string(forKey: key) { return [single] }
        guard let array = try? table.array(forKey: key) else { throw ParseError("expected a key or an array of keys") }
        return try (0..<array.count).map { i in
            guard let value = try? array.string(atIndex: i) else { throw ParseError("expected a key or an array of keys") }
            return value
        }
    }

    struct ParseError: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }
}

/// Current Codex TUI keymap with live updates.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `keymaps()` returns a new stream per call. The first element is the current keymap; later elements follow
///   changes of the file, each a complete `CodexKeymap`. Elements repeat only on change.
/// - Parse problems do not fail the stream: they appear in `CodexKeymap.issues` (rules:
///   `CodexKeymap(configTOML:keepingOnSyntaxError:)`). A TOML syntax error keeps the last keymap that parsed, or the
///   defaults before any did.
/// - The stream fails only when the file exists and cannot be read (`KeymapError.io`).
/// - Runs until the consumer cancels.
public protocol CodexKeymapSource: Sendable {
    func keymaps() -> AsyncThrowingStream<CodexKeymap, Error>
}

/// `CodexKeymapSource` over `$CODEX_HOME/config.toml`, read only. A missing file yields `CodexKeymap.defaults`.
/// Watching: as `FileKeymapSource`. A running Codex TUI applies keymap changes only at its next start.
public struct FileCodexKeymapSource: CodexKeymapSource {
    public let configURL: URL

    public init(configURL: URL) {
        self.configURL = configURL
    }

    public func keymaps() -> AsyncThrowingStream<CodexKeymap, Error> {
        let url = configURL
        return watchedFileStream(url: url, initial: CodexKeymap.defaults) { lastValid in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return (CodexKeymap.defaults, valid: CodexKeymap.defaults)
            } catch {
                throw KeymapError.io(path: url.path, reason: error.localizedDescription)
            }
            let keymap = CodexKeymap(configTOML: String(decoding: data, as: UTF8.self), keepingOnSyntaxError: lastValid)
            return (keymap, valid: keymap.error == nil ? keymap : nil)
        }
    }
}
