import Foundation
import TOMLDecoder

extension Keymap {
    /// Herdr default bindings, parsed from `defaultsTOML` (see `scripts/generate-keymap-defaults.sh`).
    public static let herdrDefaults: Keymap = {
        let defaults = KeysParser.parse(
            defaultsTOML, over: Keymap(prefix: KeyChord(.character("b"), modifiers: .ctrl)), keepingOnSyntaxError: nil
        )
        assert(defaults.issues.isEmpty, "Herdr defaults do not parse: \(defaults.issues)")
        return defaults
    }()

    /// Parses the contents of `config.toml` and merges its `[keys]` table over `herdrDefaults`.
    ///
    /// Merge rules:
    /// - `prefix` replaces the default prefix.
    /// - An action key replaces every default trigger of the action; `""` unbinds the action.
    /// - An indexed key (`switch_tab`, `switch_workspace`, `focus_agent`) needs a `1..9` range and replaces the whole
    ///   family (`switch_tab = "alt+1..9"` binds `switchTab(1)` to `alt+1`, and so on).
    /// - `[keys.indexed]` (`tabs`, `workspaces`, `agents` = modifier prefix) adds direct `<modifiers>+1..9` triggers
    ///   to the family, after the action keys apply.
    /// - `[[keys.command]]` entries are appended to `commands`.
    /// - A broken entry keeps its default and adds a `.warning` to `issues`.
    /// - A TOML syntax error applies nothing: the result is `fallback` with one `.error` issue in place of its own.
    ///   Pass the last keymap that parsed, so one typo does not revert every user binding.
    public init(configTOML: String, keepingOnSyntaxError fallback: Keymap = .herdrDefaults) {
        self = KeysParser.parse(configTOML, over: .herdrDefaults, keepingOnSyntaxError: fallback)
    }
}

extension Keymap {
    /// Warning that the embedded Herdr defaults (`defaultsHerdrVersion`) may differ from the installed Herdr; nil when
    /// the versions match. Accepts `herdr --version` output (`herdr 0.9.5`) and bare or `v`-prefixed versions.
    public static func defaultsWarning(installedHerdrVersion: String) -> KeymapDiagnostic? {
        var installed = installedHerdrVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if installed.hasPrefix("herdr ") { installed = String(installed.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if installed.hasPrefix("v") { installed.removeFirst() }
        guard installed != defaultsHerdrVersion else { return nil }
        return KeymapDiagnostic(
            .warning,
            "Default key bindings come from Herdr \(defaultsHerdrVersion), but Herdr \(installed) is installed; "
                + "actions not set in config.toml may use other keys in Herdr."
        )
    }
}

/// `[keys]` table parser; see `Keymap(configTOML:)` for the rules.
enum KeysParser {
    static let indexedFamilies: [String: @Sendable (Int) -> HerdrAction] = [
        "switch_tab": HerdrAction.switchTab, "switch_workspace": HerdrAction.switchWorkspace,
        "focus_agent": HerdrAction.focusAgent,
    ]
    static let legacyIndexed = ["tabs": "switch_tab", "workspaces": "switch_workspace", "agents": "focus_agent"]

    /// `fallback` nil: a syntax error returns `base` with the error.
    static func parse(_ source: String, over base: Keymap, keepingOnSyntaxError fallback: Keymap?) -> Keymap {
        var keymap = base
        let keys: TOMLTable
        do {
            let root = try TOMLTable(source: source)
            guard root.contains(key: "keys") else { return keymap }
            keys = try root.table(forKey: "keys")
        } catch {
            var kept = fallback ?? base
            kept.issues = [KeymapDiagnostic(.error, "config.toml not applied: \(error)")]
            return kept
        }

        // Sorted for stable diagnostics; TOMLTable key order is not part of its API.
        for key in keys.keys.sorted() {
            switch key {
            case "prefix": parsePrefix(keys, into: &keymap)
            case "indexed", "command": continue
            default: parseAction(key, keys, into: &keymap)
            }
        }
        if keys.contains(key: "indexed") { parseLegacyIndexed(keys, into: &keymap) }
        if keys.contains(key: "command") { parseCommands(keys, into: &keymap) }
        return keymap
    }

    private static func parsePrefix(_ keys: TOMLTable, into keymap: inout Keymap) {
        guard let text = try? keys.string(forKey: "prefix") else {
            keymap.warn("keys.prefix: expected a string")
            return
        }
        guard let chord = KeyChord(herdr: text) else {
            keymap.warn("keys.prefix: invalid key \"\(text)\"")
            return
        }
        keymap.prefix = chord
    }

    private static func parseAction(_ key: String, _ keys: TOMLTable, into keymap: inout Keymap) {
        let family = indexedFamilies[key]
        let action = family == nil ? HerdrAction(configKey: key) : nil
        guard family != nil || action != nil else {
            keymap.warn("keys.\(key): unknown action")
            return
        }
        let values: [String]
        do {
            values = try strings(keys, key)
        } catch {
            keymap.warn("keys.\(key): \(error.message)")
            return
        }
        var triggers: [HerdrAction: [KeyTrigger]] = [:]
        for value in values where !value.trimmingCharacters(in: .whitespaces).isEmpty {
            do {
                let binding = try Binding(value)
                if let family {
                    guard let range = binding.range else { throw ParseError("\"\(value)\" needs a range such as 1..9") }
                    for i in range { triggers[family(i), default: []].append(binding.trigger(index: i)) }
                } else if let action {
                    guard binding.range == nil else { throw ParseError("\"\(value)\": ranges apply only to indexed actions") }
                    triggers[action, default: []].append(binding.trigger(index: nil))
                }
            } catch {
                keymap.warn("keys.\(key): \(error.message)")
                return
            }
        }
        if let family {
            for i in 1...9 { keymap.bindings[family(i)] = nil }
        } else if let action {
            keymap.bindings[action] = nil
        }
        for (action, list) in triggers { keymap.bindings[action] = deduplicated(list) }
    }

    private static func parseLegacyIndexed(_ keys: TOMLTable, into keymap: inout Keymap) {
        guard let table = try? keys.table(forKey: "indexed") else {
            keymap.warn("keys.indexed: expected a table")
            return
        }
        for name in table.keys.sorted() {
            guard let familyKey = legacyIndexed[name], let family = indexedFamilies[familyKey] else {
                keymap.warn("keys.indexed.\(name): unknown entry (expected tabs, workspaces or agents)")
                continue
            }
            guard let modifiers = try? table.string(forKey: name) else {
                keymap.warn("keys.indexed.\(name): expected a string")
                continue
            }
            let trimmed = modifiers.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            do {
                let binding = try Binding(trimmed + "+1..9")
                guard let range = binding.range else { throw ParseError("missing range") }
                for i in range {
                    let action = family(i)
                    keymap.bindings[action] = deduplicated(keymap.bindings[action, default: []] + [binding.trigger(index: i)])
                }
            } catch {
                keymap.warn("keys.indexed.\(name): invalid modifiers \"\(modifiers)\"")
            }
        }
    }

    private static func parseCommands(_ keys: TOMLTable, into keymap: inout Keymap) {
        guard let array = try? keys.array(forKey: "command") else {
            keymap.warn("keys.command: expected an array of tables ([[keys.command]])")
            return
        }
        for i in 0..<array.count {
            let label = "keys.command[\(i)]"
            do {
                let entry = try array.table(atIndex: i)
                guard let key = try? entry.string(forKey: "key") else { throw ParseError("missing key") }
                let binding = try Binding(key)
                guard binding.range == nil else { throw ParseError("\"\(key)\": ranges apply only to indexed actions") }
                guard let type = try? entry.string(forKey: "type") else { throw ParseError("missing type") }
                guard let kind = KeyCommand.Kind(rawValue: type) else {
                    throw ParseError("type \"\(type)\" is not shell, pane or popup")
                }
                guard let command = try? entry.string(forKey: "command") else { throw ParseError("missing command") }
                keymap.commands.append(KeyCommand(
                    trigger: binding.trigger(index: nil), kind: kind, command: command,
                    width: try extent(entry, "width"), height: try extent(entry, "height")
                ))
            } catch let error as ParseError {
                keymap.warn("\(label): \(error.message)")
            } catch {
                keymap.warn("\(label): expected a table")
            }
        }
    }

    private static func extent(_ table: TOMLTable, _ key: String) throws -> KeyCommand.Extent? {
        guard table.contains(key: key) else { return nil }
        if let cells = try? table.integer(forKey: key), cells > 0 { return .cells(Int(cells)) }
        if let text = try? table.string(forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("%"), let percent = Int(trimmed.dropLast()), (1...100).contains(percent) {
                return .percent(percent)
            }
            if let cells = Int(trimmed), cells > 0 { return .cells(cells) }
        }
        throw ParseError("\(key) must be a positive number of cells or a percentage such as \"80%\"")
    }

    /// A string or an array of strings.
    private static func strings(_ table: TOMLTable, _ key: String) throws -> [String] {
        if let single = try? table.string(forKey: key) { return [single] }
        guard let array = try? table.array(forKey: key) else { throw ParseError("expected a string or an array of strings") }
        return try (0..<array.count).map { i in
            guard let value = try? array.string(atIndex: i) else { throw ParseError("expected a string or an array of strings") }
            return value
        }
    }

    private static func deduplicated(_ triggers: [KeyTrigger]) -> [KeyTrigger] {
        var seen = Set<KeyTrigger>()
        return triggers.filter { seen.insert($0).inserted }
    }

    /// One binding string: optional `prefix+`, chord, optional `N..M` range as the last token.
    struct Binding {
        var prefixed: Bool
        /// Chord per index for a ranged binding; nil for a plain one.
        var ranged: [Int: KeyChord]?
        /// The chord of a plain binding.
        var chord: KeyChord?

        var range: ClosedRange<Int>?

        init(_ text: String) throws {
            var tokens = text.trimmingCharacters(in: .whitespaces).lowercased()
                .split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            prefixed = tokens.first == "prefix"
            if prefixed { tokens.removeFirst() }
            guard let last = tokens.popLast(), !last.isEmpty else { throw ParseError("invalid key \"\(text)\"") }
            let bounds = last.split(separator: ".", omittingEmptySubsequences: false)
            if bounds.count == 3, bounds[1].isEmpty, let low = Int(bounds[0]), let high = Int(bounds[2]) {
                guard 1 <= low, low <= high, high <= 9 else { throw ParseError("range \"\(last)\" must lie within 1..9") }
                var chords: [Int: KeyChord] = [:]
                for i in low...high {
                    guard let chord = KeyChord(herdr: (tokens + [String(i)]).joined(separator: "+")) else {
                        throw ParseError("invalid key \"\(text)\"")
                    }
                    chords[i] = chord
                }
                ranged = chords
                range = low...high
            } else {
                guard let chord = KeyChord(herdr: (tokens + [last]).joined(separator: "+")) else {
                    throw ParseError("invalid key \"\(text)\"")
                }
                self.chord = chord
            }
        }

        /// The trigger for `index` of a ranged binding, or of the plain chord when `index` is nil.
        func trigger(index: Int?) -> KeyTrigger {
            guard let chord = index.flatMap({ ranged?[$0] }) ?? chord else {
                preconditionFailure("trigger(index:) called with an index outside the parsed range")
            }
            return prefixed ? .afterPrefix(chord) : .direct(chord)
        }
    }

    struct ParseError: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }
}

private extension Keymap {
    mutating func warn(_ message: String) { issues.append(KeymapDiagnostic(.warning, message)) }
}

private extension Error {
    var message: String { (self as? KeysParser.ParseError)?.message ?? String(describing: self) }
}
