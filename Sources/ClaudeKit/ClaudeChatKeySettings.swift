import AgentKit
import Foundation
import HerdrKit
import KeymapKit

/// `ChatKeySettings` over the `Scroll` context of Claude Code `keybindings.json` (`~/.claude/keybindings.json`).
///
/// Mapping: the scroll actions of the chat map to the Claude Code actions of the same name (`scroll:pageUp`); Claude
/// Code has no setting for interrupt and exit (Ctrl+C and Ctrl+D are reserved).
///
/// Write rules, on top of the `ChatKeySettings` contract: each changed sequence becomes an entry of the `Scroll` block
/// that last binds the same sequence, else of the last `Scroll` block, else of a new `Scroll` block at the end; a
/// sequence the action no longer gets is set to `null`, since a default binding returns when its entry goes. Existing
/// key text is reused, so `PageUp` stays `PageUp`.
public struct ClaudeChatKeySettings: ChatKeySettings {
    public let url: URL

    public init(url: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/keybindings.json")) {
        self.url = url
    }

    public var configPath: String { (url.path as NSString).abbreviatingWithTildeInPath }

    public var actions: [ChatKeyAction] { [.lineUp, .lineDown, .halfPageUp, .halfPageDown, .pageUp, .pageDown, .top, .bottom] }

    public func canExpress(_ sequence: [KeyChord]) -> Bool {
        !sequence.isEmpty && !(sequence.count == 1 && ClaudeKeymap.reserved.contains(sequence[0].normalized))
    }

    public func read() throws -> [ChatKeyAction: [[KeyChord]]] {
        let keymap = try keymap(ConfigFile.contents(of: url))
        return Dictionary(uniqueKeysWithValues: actions.map { ($0, keymap.sequences(for: Self.action($0), in: [.scroll])) })
    }

    @discardableResult
    public func write(_ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> Bool {
        let path = configPath
        do {
            return try ConfigFile.update(url) { data in try edit(data, bindings) }
        } catch let error as AgentError {
            throw error
        } catch {
            throw AgentError.rejected("Cannot edit \(path): \(error.localizedDescription)")
        }
    }

    private func edit(_ data: Data?, _ bindings: [ChatKeyAction: [[KeyChord]]]) throws -> Data? {
        let keymap = try keymap(data)
        var entries: [[KeyChord]: JSONValue] = [:]
        for action in actions {
            guard let wanted = bindings[action]?.map({ $0.map(\.normalized) }) else { continue }
            for sequence in keymap.sequences(for: Self.action(action), in: [.scroll]) where !wanted.contains(sequence) {
                if entries[sequence] == nil { entries[sequence] = .null }
            }
        }
        for action in actions {
            guard let wanted = bindings[action]?.map({ $0.map(\.normalized) }) else { continue }
            let current = keymap.sequences(for: Self.action(action), in: [.scroll])
            for sequence in wanted where !current.contains(sequence) {
                entries[sequence] = .string(action.rawValue)
            }
        }
        if entries.isEmpty { return nil }

        var root = try data.map { try JSONValue.parse($0) }?.objectValue ?? [:]
        var blocks = root["bindings"]?.arrayValue ?? []
        let scroll = blocks.indices.filter { blocks[$0].objectValue?["context"]?.stringValue == ClaudeKeyContext.scroll.rawValue }
        var appended: [String: JSONValue] = [:]
        for (sequence, value) in entries.sorted(by: { ChatKeymap.text($0.key) < ChatKeymap.text($1.key) }) {
            // The last block that binds the sequence decides it; another spelling elsewhere would be overridden.
            let owner = scroll.reversed().lazy.compactMap { index in
                Self.entries(of: blocks[index]).keys.first { ClaudeKeymap.parseKeystrokes($0)?.map(\.normalized) == sequence }
                    .map { (index, $0) }
            }.first
            if let (index, key) = owner ?? scroll.last.map({ ($0, ChatKeymap.text(sequence)) }) {
                var block = blocks[index].objectValue ?? [:]
                var members = Self.entries(of: blocks[index])
                members[key] = value
                block["bindings"] = .object(members)
                blocks[index] = .object(block)
            } else {
                appended[ChatKeymap.text(sequence)] = value
            }
        }
        if !appended.isEmpty {
            blocks.append(.object(["context": .string(ClaudeKeyContext.scroll.rawValue), "bindings": .object(appended)]))
        }
        root["bindings"] = .array(blocks)
        guard let data else { return Data((JSONText.serialized(.object(root)) + "\n").utf8) }
        return try JSONText.edited(data, to: .object(root))
    }

    /// The keymap of the file; throws when Claude Code would not apply the file.
    private func keymap(_ data: Data?) throws -> ClaudeKeymap {
        guard let data else { return .defaults }
        let keymap = ClaudeKeymap(json: String(decoding: data, as: UTF8.self))
        if let error = keymap.error { throw AgentError.rejected("Cannot read \(configPath): \(error.message)") }
        return keymap
    }

    private static func entries(of block: JSONValue) -> [String: JSONValue] {
        block.objectValue?["bindings"]?.objectValue ?? [:]
    }

    static func action(_ action: ChatKeyAction) -> ClaudeKeyAction { ClaudeKeyAction(rawValue: action.rawValue) }
}
