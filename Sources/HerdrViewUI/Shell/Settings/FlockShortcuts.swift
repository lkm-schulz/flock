import AgentKit
import Foundation
import KeymapKit
import ShellKit

package struct FlockShortcuts: Sendable {
    typealias Bindings = FlockShortcutFile.Bindings
    let store: FlockShortcutStore
    let agent: @Sendable (AgentKind, Bindings) -> FlockAgentShortcuts
    let importClaude: @Sendable () throws -> Bindings

    package init(
        store: FlockShortcutStore,
        agent: @escaping @Sendable (AgentKind, [String: [String]]) -> FlockAgentShortcuts,
        importClaude: @escaping @Sendable () throws -> [String: [String]]
    ) {
        self.store = store
        self.agent = agent
        self.importClaude = importClaude
    }

    func importKeys(from kind: AgentKind, settings: any ChatKeySettings) async throws -> Int {
        let (chat, actions, skipped) = try await Task.detached {
            let source = try settings.read()
            var chat: Bindings = [:]
            var skipped = 0
            for action in settings.actions {
                guard let keys = source[action] else { continue }
                let safe = keys.filter { sequence in
                    !ChatKeymap.editsText(sequence) && !sequence.contains { $0.modifiers.contains(.cmd) }
                }
                skipped += keys.count - safe.count
                // A terminal pager's typing keys must not clear a working Flock shortcut.
                if !safe.isEmpty || keys.isEmpty { chat[action.rawValue] = safe.map(ChatKeymap.text) }
            }
            return (chat, kind == .claude ? try importClaude() : [:], skipped)
        }.value
        try await store.update { file in
            file.bindings.merge(chat) { _, new in new }
            for (action, keys) in actions { file.setAgent(kind.rawValue, action: action, keys: keys) }
        }
        return skipped
    }
}

struct ShortcutEditor {
    enum Target: Hashable, Sendable {
        case window(String)
        case chat(ChatKeyAction)
        case agent(AgentKind, String)

        func set(_ keys: [String]?, in file: inout FlockShortcutFile) {
            switch self {
            case let .window(name): file.window[name] = keys
            case let .chat(action): file.bindings[action.rawValue] = keys
            case let .agent(kind, name): file.setAgent(kind.rawValue, action: name, keys: keys)
            }
        }

        func overridden(in file: FlockShortcutFile) -> Bool {
            switch self {
            case let .window(name): file.window[name] != nil
            case let .chat(action): file.bindings[action.rawValue] != nil
            case let .agent(kind, name): file.agents[kind.rawValue]?[name] != nil
            }
        }
    }

    struct Row: Identifiable {
        let id: Target
        let title: String
        let sequences: [[KeyChord]]
        let defaults: [[KeyChord]]
        var window: FlockWindowShortcut?
        var conflicts: [String] = []

        var isPrefix: Bool { window?.isPrefix == true }

        func changing(_ previous: [KeyChord]?, to new: [KeyChord]?) -> [[KeyChord]] {
            var result = sequences
            if let previous, let index = result.firstIndex(of: previous) {
                result.remove(at: index)
                if let new, !result.contains(new) { result.insert(new, at: index) }
            } else if let new, !result.contains(new) {
                result.append(new)
            }
            return result
        }
    }

    struct Group: Identifiable {
        let id: String
        var rows: [Row]
    }

    let windows: FlockWindowShortcuts
    var groups: [Group]
    var issues: [String]
    let prefix: KeyChord?

    init(
        keymap: Keymap, file: FlockShortcutFile, prefixEnabled: Bool,
        agents: [(AgentKind, String, FlockAgentShortcuts)]
    ) {
        let shortcuts = FlockWindowShortcuts(keymap: keymap, overrides: file.window, prefixEnabled: prefixEnabled)
        windows = shortcuts
        prefix = prefixEnabled ? shortcuts.rows.first(where: \.isPrefix)?.sequences.first?.first : nil
        let chat = file.chat
        let chatDefaults = FlockShortcutFile().chat
        issues = keymap.diagnostics + shortcuts.issues + chat.issues.map(\.message)
        groups = ["Windows", "Workspaces", "Sessions"].map { name in
            Group(id: name, rows: shortcuts.rows.filter { $0.group == name }.map {
                Row(id: .window($0.id), title: $0.title, sequences: $0.sequences, defaults: $0.defaults, window: $0)
            })
        }
        groups.append(Group(id: "Chat", rows: ChatKeyAction.allCases.map {
            Row(id: .chat($0), title: $0.title, sequences: chat.sequences(for: $0), defaults: chatDefaults.sequences(for: $0))
        }))
        for (kind, name, agent) in agents where !agent.rows.isEmpty {
            issues += agent.keymap.issues.map(\.message)
            groups.append(Group(id: name, rows: agent.rows.map {
                Row(id: .agent(kind, $0.id), title: $0.title, sequences: $0.sequences, defaults: $0.defaults)
            }))
        }
        markConflicts(prefixEnabled: prefixEnabled)
    }

    private mutating func markConflicts(prefixEnabled: Bool) {
        // Each dispatcher consumes a matching first key before the next scope can see it.
        var byFirst: [KeyChord: [(Int, Int, [KeyChord])]] = [:]
        let hasPrefix = prefixEnabled && windows.rows.contains { $0.sequences.contains { $0.count > 1 } }
        for (g, group) in groups.enumerated() {
            for (r, row) in group.rows.enumerated() where !row.isPrefix || hasPrefix {
                for keys in row.sequences {
                    guard let first = keys.first, prefixEnabled || row.window == nil || keys.count == 1 else { continue }
                    for (i, j, other) in byFirst[first] ?? [] {
                        let earlier = groups[i].rows[j]
                        if case .agent = earlier.id, case .agent = row.id, i != g { continue }
                        if earlier.window != nil {
                            // The prefix row represents all window sequences outside the window scope.
                            if row.window == nil && other.count > 1 { continue }
                            if row.window != nil && keys != other { continue }
                        } else if i == g && !keys.starts(with: other) && !other.starts(with: keys) {
                            continue
                        }
                        let firstName = groups[i].id + " / " + earlier.title
                        let secondName = group.id + " / " + row.title
                        if !groups[g].rows[r].conflicts.contains(firstName) { groups[g].rows[r].conflicts.append(firstName) }
                        if !groups[i].rows[j].conflicts.contains(secondName) { groups[i].rows[j].conflicts.append(secondName) }
                    }
                    byFirst[first, default: []].append((g, r, keys))
                }
            }
        }
    }

    func refusal(_ sequence: [KeyChord], for row: Row) -> String? {
        guard let first = sequence.first else { return nil }
        if let window = row.window { return windows.refusal(first, for: window) }
        if row.defaults.contains(sequence) { return nil }
        return ChatKeyRecording.refusal(first)?.message
    }

    func encoded(_ sequences: [[KeyChord]], for row: Row) -> [String] {
        if let window = row.window { return windows.encoded(sequences, for: window) }
        return sequences.map(ChatKeymap.text)
    }
}
