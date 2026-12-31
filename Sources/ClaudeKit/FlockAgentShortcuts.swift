import AgentKit
import Foundation
import KeymapKit

extension FlockAgentShortcuts {
    package init(kind: AgentKind, overrides: [String: [String]], configPath: String = "~/Library/Application Support/Flock/shortcuts.json") {
        let native = AgentKeymap(claude: .defaults)
        var menu = native.menuItems.filter { item in
            switch item.action {
            case .toggleFastMode: kind == .claude || kind == .codex
            case .cycleMode: kind == .claude || kind == .antigravity || kind == .codex
            case .externalEditor: true
            default: false
            }
        }
        if kind == .codex, let index = menu.firstIndex(where: { $0.action == .cycleMode }) {
            menu[index].title = "Toggle Plan Mode"
        }
        if kind == .claude {
            for name in overrides.keys.sorted() {
                let key = ClaudeKeyAction(rawValue: name)
                guard case let .slashCommand(command) = ClaudeKeyRouter.action(key) else { continue }
                menu.append(.init(title: "/\(command)", name: name, action: .slashCommand(command), section: .commands))
            }
        }
        let actions: [(ClaudeKeyAction, String)] = [
            (.modelPicker, "Choose Model"),
            (.command("effort"), "Choose Effort"),
            (.historyPrevious, "Previous Prompt"),
            (.historyNext, "Next Prompt"),
            (.cancel, "Cancel"),
            (.queueSubmit, "Queue Message"),
        ] + menu.map { (ClaudeKeyAction(rawValue: $0.name), $0.title) }

        var rows: [FlockAgentShortcut] = []
        var bindings: [AgentKeyBinding] = []
        var issues: [KeymapDiagnostic] = []
        for (key, title) in actions {
            let name = key.rawValue
            let defaults = switch (key, kind) {
            case (.queueSubmit, _), (_, .claude): native.sequences(named: name)
            case (_, .codex): Self.codexDefaults(for: key)
            default: [[KeyChord]]()
            }
            var sequences = defaults
            if let values = overrides[name] {
                sequences = []
                for value in values {
                    guard let sequence = ClaudeKeymap.parseKeystrokes(value)?.map(\.normalized),
                          defaults.contains(sequence) || Self.canRecord(sequence)
                    else {
                        issues.append(.init(.warning, "\(name) \"\(value)\" skipped: invalid shortcut"))
                        continue
                    }
                    if !sequences.contains(sequence) { sequences.append(sequence) }
                }
            }
            rows.append(.init(id: name, title: title, sequences: sequences, defaults: defaults))
            bindings += sequences.map {
                AgentKeyBinding(context: "Chat", sequence: $0, name: name, action: ClaudeKeyRouter.action(key), isActive: true)
            }
        }
        let keymap = AgentKeymap(
            bindings: bindings, routing: bindings, chordTimeout: native.chordTimeout, menuItems: menu,
            settingShortcuts: native.settingShortcuts, configPath: configPath,
            issues: issues
        )
        self.init(keymap: keymap, rows: rows)
    }

    private static func codexDefaults(for key: ClaudeKeyAction) -> [[KeyChord]] {
        switch key {
        case .historyPrevious: CodexKeymap.defaults.sequences(context: "editor", action: "move_up")
        case .historyNext: CodexKeymap.defaults.sequences(context: "editor", action: "move_down")
        case .externalEditor: CodexKeymap.defaults.sequences(context: "global", action: "open_external_editor")
        case .cycleMode: CodexKeymap.reserved.filter { $0.name == "fixed.cycle_collaboration_mode" }.map { [$0.chord] }
        case .cancel: CodexKeymap.reserved.filter { $0.name == "fixed.backtrack" }.map { [$0.chord] }
        default: []
        }
    }

    package static func importClaude(url: URL = ClaudeChatKeySettings().url) throws -> [String: [String]] {
        let source = ClaudeKeymap(json: try String(contentsOf: url, encoding: .utf8))
        if let error = source.error { throw AgentError.rejected("Cannot read \(url.path): \(error.message)") }
        let defaults = FlockAgentShortcuts(kind: .claude, overrides: [:]).rows
        var result = Dictionary(uniqueKeysWithValues: defaults.map { ($0.id, [String]()) })
        var seen: Set<[KeyChord]> = []
        // Keep the first binding in context order, including keys shadowed by terminal-only actions.
        for binding in AgentKeymap(claude: source).routing where seen.insert(binding.sequence).inserted {
            guard let action = binding.action, action != .sendKeys else { continue }
            let name: String
            switch action {
            case .openMenu(.model): name = ClaudeKeyAction.modelPicker.rawValue
            case .toggleFastMode: name = ClaudeKeyAction.fastMode.rawValue
            default: name = binding.name
            }
            guard canRecord(binding.sequence) || defaults.contains(where: {
                $0.id == name && $0.defaults.contains(binding.sequence)
            }) else { continue }
            result[name, default: []].append(ChatKeymap.text(binding.sequence))
        }
        return result
    }

    private static func canRecord(_ sequence: [KeyChord]) -> Bool {
        !ChatKeymap.editsText(sequence) && !sequence.contains { $0.modifiers.contains(.cmd) }
    }
}
