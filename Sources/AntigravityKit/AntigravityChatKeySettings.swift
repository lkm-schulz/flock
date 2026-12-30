import AgentKit
import Foundation
import HerdrKit
import KeymapKit

/// `ChatKeySettings` over the Antigravity CLI keybindings, `<gemini home>/antigravity-cli/keybindings.json`
/// (`docs/research/chat-keys.md`).
///
/// Mapping: `navigation.half_page_up`, `navigation.half_page_down`, `navigation.page_up`, `navigation.page_down`,
/// `navigation.go_to_top` and `navigation.go_to_bottom` to the scroll actions of the chat. The CLI has no line scroll
/// (`navigation.up` and `navigation.down` move a selection), and its exit and interrupt keys are protected.
///
/// Rules, on top of the `ChatKeySettings` contract:
/// - The file is one JSON object, action name to an array of single keys in Bubble Tea syntax (`ctrl+home`, `pgup`);
///   `[]` unbinds; an absent action keeps its default. A key `read` cannot map is left out; a value that is not an
///   array of strings counts as absent, as in the CLI.
/// - `write` sets the arrays of changed actions with `JSONText`, keeping the rest of the text.
public struct AntigravityChatKeySettings: ChatKeySettings {
    public let url: URL

    public init(geminiHome: URL) {
        url = geminiHome.appending(path: "antigravity-cli/keybindings.json")
    }

    static let names: [(name: String, action: ChatKeyAction)] = [
        ("navigation.half_page_up", .halfPageUp), ("navigation.half_page_down", .halfPageDown),
        ("navigation.page_up", .pageUp), ("navigation.page_down", .pageDown),
        ("navigation.go_to_top", .top), ("navigation.go_to_bottom", .bottom),
    ]

    /// CLI defaults (`agy` 1.5.24 reference and binary strings).
    static let defaults: [ChatKeyAction: [String]] = [
        .halfPageUp: ["shift+up"], .halfPageDown: ["shift+down"], .pageUp: ["pgup"], .pageDown: ["pgdown"],
        .top: ["ctrl+home"], .bottom: ["ctrl+end"],
    ]

    public var configPath: String { (url.path as NSString).abbreviatingWithTildeInPath }

    public var actions: [ChatKeyAction] { ChatKeyAction.allCases.filter { action in Self.names.contains { $0.action == action } } }

    public func canExpress(_ sequence: [KeyChord]) -> Bool {
        sequence.count == 1 && Self.text(sequence[0]) != nil
    }

    public func read() throws -> [ChatKeyAction: [[KeyChord]]] {
        let object = try Self.object(ConfigFile.contents(of: url), path: configPath)
        var result: [ChatKeyAction: [[KeyChord]]] = [:]
        for (name, action) in Self.names {
            var sequences: [[KeyChord]] = []
            for chord in Self.keys(object[name])?.compactMap(Self.chord) ?? Self.defaults[action]!.compactMap(Self.chord)
            where !sequences.contains([chord]) {
                sequences.append([chord])
            }
            result[action] = sequences
        }
        return result
    }

    @discardableResult
    public func write(_ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> Bool {
        let path = configPath
        return try ConfigFile.update(url) { data in
            var object = try Self.object(data, path: path)
            let original = object
            for (name, action) in Self.names {
                guard let sequences = bindings[action] else { continue }
                let applied = (Self.keys(object[name]) ?? Self.defaults[action]!).compactMap(Self.chord).map { [$0] }
                guard applied != sequences.map({ $0.map(\.normalized) }) else { continue }
                object[name] = .array(sequences.compactMap { $0.count == 1 ? Self.text($0[0]) : nil }.map(JSONValue.string))
            }
            if object == original { return nil }
            guard let data else { return Data((JSONText.serialized(.object(object)) + "\n").utf8) }
            do {
                return try JSONText.edited(data, to: .object(object))
            } catch let AgentError.rejected(reason) {
                throw AgentError.rejected("Cannot edit \(path): \(reason)")
            }
        }
    }

    private static func object(_ data: Data?, path: String) throws -> [String: JSONValue] {
        guard let data else { return [:] }
        guard let object = try? JSONValue.parse(data).objectValue else {
            throw AgentError.rejected("Cannot read \(path): not a JSON object")
        }
        return object
    }

    /// The keys of an entry; nil when the entry is absent or malformed, so the default applies.
    private static func keys(_ value: JSONValue?) -> [String]? {
        guard let items = value?.arrayValue else { return nil }
        let keys = items.compactMap(\.stringValue)
        return keys.count == items.count ? keys : nil
    }

    // MARK: Key syntax

    static func chord(_ text: String) -> KeyChord? {
        let aliases = ["pgup": "pageup", "pgdown": "pagedown", "pgdn": "pagedown"]
        var tokens = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = tokens.popLast(), tokens.allSatisfy(["ctrl", "alt", "shift"].contains) else { return nil }
        tokens.append(aliases[last] ?? last)
        guard let sequence = ClaudeKeymap.parseKeystrokes(tokens.joined(separator: "+")), sequence.count == 1 else { return nil }
        return sequence[0]
    }

    /// Bubble Tea name of a chord; nil for Command chords, which a terminal does not report.
    static func text(_ chord: KeyChord) -> String? {
        let chord = chord.normalized
        guard !chord.modifiers.contains(.cmd) else { return nil }
        let name: String
        switch chord.key {
        case .pageUp: name = "pgup"
        case .pageDown: name = "pgdown"
        default: name = KeyChord(chord.key).description
        }
        let modifiers: [(KeyChord.Modifiers, String)] = [(.ctrl, "ctrl"), (.alt, "alt"), (.shift, "shift")]
        return (modifiers.filter { chord.modifiers.contains($0.0) }.map(\.1) + [name]).joined(separator: "+")
    }
}
