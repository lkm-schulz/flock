import KeymapKit

package struct FlockWindowShortcut: Sendable, Hashable, Identifiable {
    package let id: String
    package let title: String
    package let group: String
    package let sequences: [[KeyChord]]
    package let defaults: [[KeyChord]]
    package var isPrefix: Bool { id == "prefix" }
}

package struct WindowBindings: Sendable {
    private let enabled: ShellKeyBindings
    private let disabled: ShellKeyBindings

    package init(overrides: [String: [String]]) {
        enabled = FlockWindowShortcuts(overrides: overrides, prefixEnabled: true).bindings
        disabled = FlockWindowShortcuts(overrides: overrides, prefixEnabled: false).bindings
    }

    package func bindings(prefixEnabled: Bool) -> ShellKeyBindings {
        prefixEnabled ? enabled : disabled
    }
}

package struct FlockWindowShortcuts: Sendable {
    /// Problem in the window shortcuts; `shortcut` names the row (`FlockWindowShortcut.id`) the problem belongs to.
    package struct Issue: Sendable, Hashable {
        package let message: String
        package let shortcut: String?
    }

    package let rows: [FlockWindowShortcut]
    package let bindings: ShellKeyBindings
    package let issues: [Issue]

    private struct Action: Sendable {
        let id: String
        let title: String
        let group: String
        let command: ShellCommand
        let actions: [HerdrAction]

        var conventions: [KeyChord] {
            switch command {
            case let .selectWorkspaceIndex(index): [KeyChord(.character(Character(String(index))), modifiers: .cmd)]
            case let .selectSessionIndex(.sessions, index): [KeyChord(.character(Character(String(index))), modifiers: .ctrl)]
            case let .selectSessionIndex(.workspaceSessions, index): [KeyChord(.character(Character(String(index))), modifiers: [.ctrl, .cmd])]
            case let .cycleRecentSession(offset): [KeyChord(.tab, modifiers: offset > 0 ? .ctrl : [.ctrl, .shift])]
            case .newWorkspace: [KeyChord(.character("n"), modifiers: [.cmd, .shift])]
            case .toggleWorkspaceCollapse: [KeyChord(.character("e"), modifiers: [.ctrl, .cmd])]
            case .toggleAllWorkspacesCollapse: [KeyChord(.character("e"), modifiers: [.ctrl, .cmd, .shift])]
            // ⌘= and ⇧⌘= are the plus key on layouts that type + with shift.
            case let .resizeFonts(points) where points > 0:
                [
                    KeyChord(.character("+"), modifiers: .cmd), KeyChord(.character("="), modifiers: .cmd),
                    KeyChord(.character("="), modifiers: [.cmd, .shift]),
                ]
            case .resizeFonts: [KeyChord(.character("-"), modifiers: .cmd)]
            case .resetFontSizes: [KeyChord(.character("0"), modifiers: .cmd)]
            case .openInTerminal: [KeyChord(.character("t"), modifiers: [.ctrl, .cmd])]
            case .closeWindow: [KeyChord(.character("w"), modifiers: [.cmd, .shift])]
            case .closePane: [KeyChord(.character("w"), modifiers: [.ctrl, .shift])]
            case .findInChat: [KeyChord(.character("f"), modifiers: .cmd)]
            case .searchMessages: [KeyChord(.character("f"), modifiers: [.cmd, .shift])]
            case .commandPalette: ShellKeyBindings.appShortcuts.filter { $0.command == .commandPalette }.map(\.chord)
            case .findNext: [KeyChord(.character("g"), modifiers: .cmd)]
            case .findPrevious: [KeyChord(.character("g"), modifiers: [.cmd, .shift])]
            case .renamePane: [KeyChord(.character("r"), modifiers: .cmd)]
            case .generateSessionTitle: [KeyChord(.character("r"), modifiers: [.ctrl, .shift])]
            case .copySessionID: [KeyChord(.character("i"), modifiers: [.ctrl, .shift])]
            case .reopenSession: [KeyChord(.character("t"), modifiers: [.cmd, .shift])]
            case let .cycleSession(.sessions, offset): [KeyChord(.character(offset < 0 ? "h" : "l"), modifiers: .ctrl)]
            case let .selectWorkspace(offset): [KeyChord(.character(offset < 0 ? "k" : "j"), modifiers: [.ctrl, .cmd])]
            case let .moveWorkspace(offset): [KeyChord(.character(offset < 0 ? "h" : "l"), modifiers: [.ctrl, .alt])]
            case let .moveTab(offset): [KeyChord(.character(offset < 0 ? "k" : "j"), modifiers: [.ctrl, .alt])]
            case let .cycleSession(.workspaceSessions, offset):
                [KeyChord(.character(offset < 0 ? "h" : "l"), modifiers: [.ctrl, .cmd])]
                    + actions.flatMap { ShortcutPolicy.macConventions[$0] ?? [] }
            case let .focusSplit(offset):
                [
                    KeyChord(.character(offset < 0 ? "h" : "l"), modifiers: [.ctrl, .shift]),
                    KeyChord(.character(offset < 0 ? "[" : "]"), modifiers: .ctrl),
                ]
            default: actions.flatMap { ShortcutPolicy.macConventions[$0] ?? [] }
            }
        }

        init(_ id: String, _ title: String, _ group: String, _ command: ShellCommand, _ actions: HerdrAction...) {
            self.id = id
            self.title = title
            self.group = group
            self.command = command
            self.actions = actions
        }
    }

    private static let actions: [Action] = {
        var result: [Action] = [
            Action("new_split", "New Split", "Windows", .newSplit),
            Action("close_split", "Close Split", "Windows", .closeSplit),
            Action("close_window", "Close Window", "Windows", .closeWindow),
            // Splits sit side by side: Herdr focus right and left map to them, focus down and up have no counterpart.
            Action("next_split", "Next Split", "Windows", .focusSplit(offset: 1), .cyclePaneNext, .focusPaneRight),
            Action("previous_split", "Previous Split", "Windows", .focusSplit(offset: -1), .cyclePanePrevious, .focusPaneLeft),
            Action("zoom", "Zoom Split", "Windows", .toggleZoom, .zoom),
            Action("toggle_sidebar", "Toggle Sidebar", "Windows", .toggleSidebar, .toggleSidebar),
            Action("increase_font_size", "Increase Font Size", "Windows", .resizeFonts(by: 1)),
            Action("decrease_font_size", "Decrease Font Size", "Windows", .resizeFonts(by: -1)),
            Action("reset_font_size", "Reset Font Size", "Windows", .resetFontSizes),
            Action("copy_plain_text", "Copy as Plain Text", "Windows", .copyPlainText),
            Action("settings", "Settings", "Windows", .openSettings, .settings),
            Action("new_workspace", "New Workspace", "Workspaces", .newWorkspace, .newWorkspace),
            Action("rename_workspace", "Rename Workspace", "Workspaces", .renameWorkspace, .renameWorkspace),
            Action("close_workspace", "Close Workspace", "Workspaces", .closeWorkspace, .closeWorkspace),
            Action("move_workspace_up", "Move Workspace Up", "Workspaces", .moveWorkspace(offset: -1)),
            Action("move_workspace_down", "Move Workspace Down", "Workspaces", .moveWorkspace(offset: 1)),
            Action("toggle_workspace_collapse", "Collapse or Expand Workspace", "Workspaces", .toggleWorkspaceCollapse),
            Action("toggle_all_workspaces_collapse", "Collapse or Expand All Workspaces", "Workspaces", .toggleAllWorkspacesCollapse),
            Action("next_workspace", "Next Workspace", "Workspaces", .selectWorkspace(offset: 1), .nextWorkspace),
            Action("previous_workspace", "Previous Workspace", "Workspaces", .selectWorkspace(offset: -1), .previousWorkspace),
            Action("new_session", "New Session", "Sessions", .newTab, .newTab),
            Action("reopen_session", "Reopen Last Archived Session", "Sessions", .reopenSession),
            Action("open_in_terminal", "Open in Terminal", "Sessions", .openInTerminal),
            Action("new_terminal", "New Terminal in Split", "Sessions", .herdrSplit(.right), .splitVertical),
            Action("rename_session", "Rename Session", "Sessions", .renamePane, .renamePane, .renameTab),
            Action("generate_session_title", "Generate Session Title", "Sessions", .generateSessionTitle),
            Action("copy_session_id", "Copy Session ID", "Sessions", .copySessionID),
            Action("archive_session", "Archive Session", "Sessions", .closePane, .closePane, .closeTab),
            Action("move_session_up", "Move Session Up", "Sessions", .moveTab(offset: -1), .moveTabPrevious),
            Action("move_session_down", "Move Session Down", "Sessions", .moveTab(offset: 1), .moveTabNext),
            Action("recent_session", "Cycle Recent Sessions", "Sessions", .cycleRecentSession(offset: 1)),
            Action("recent_session_reverse", "Cycle Recent Sessions in Reverse", "Sessions", .cycleRecentSession(offset: -1)),
            Action("find_in_chat", "Find in Chat", "Search", .findInChat),
            Action("find_next", "Find Next", "Search", .findNext),
            Action("find_previous", "Find Previous", "Search", .findPrevious),
            Action("search_messages", "Search All Chats", "Search", .searchMessages),
            Action("switch_session", "Switch to Session", "Sessions", .quickSwitch, .workspacePicker, .goto),
            Action("next_global_session", "Next Session", "Sessions", .cycleSession(.sessions, offset: 1)),
            Action("previous_global_session", "Previous Session", "Sessions", .cycleSession(.sessions, offset: -1)),
            Action("next_session", "Next Session in Workspace", "Sessions", .cycleSession(.workspaceSessions, offset: 1), .nextTab),
            Action("previous_session", "Previous Session in Workspace", "Sessions", .cycleSession(.workspaceSessions, offset: -1), .previousTab),
            Action("waiting_agent", "Next Waiting Agent", "Sessions", .selectWaitingAgent, .openNotificationTarget),
            Action("next_global_agent", "Next Agent", "Sessions", .cycleSession(.agents, offset: 1), .nextAgent),
            Action("previous_global_agent", "Previous Agent", "Sessions", .cycleSession(.agents, offset: -1), .previousAgent),
            Action("next_workspace_agent", "Next Agent in Workspace", "Sessions", .cycleSession(.workspaceAgents, offset: 1)),
            Action("previous_workspace_agent", "Previous Agent in Workspace", "Sessions", .cycleSession(.workspaceAgents, offset: -1)),
            Action("command_palette", "Command Palette", "Windows", .commandPalette),
        ]
        for i in 1...9 {
            result.append(Action("workspace_\(i)", "Workspace \(i)", "Workspaces", .selectWorkspaceIndex(i), .switchWorkspace(i)))
        }
        for i in 1...9 {
            result.append(Action("global_session_\(i)", "Session \(i) Across Workspaces", "Sessions", .selectSessionIndex(.sessions, i)))
        }
        for i in 1...9 {
            result.append(Action("workspace_session_\(i)", "Session \(i) in Workspace", "Sessions", .selectSessionIndex(.workspaceSessions, i), .switchTab(i)))
        }
        for i in 1...9 {
            result.append(Action("workspace_agent_\(i)", "Agent \(i) in Current Workspace", "Sessions", .selectSessionIndex(.workspaceAgents, i)))
        }
        for i in 1...9 {
            result.append(Action("global_agent_\(i)", "Agent \(i) Across Workspaces", "Sessions", .selectSessionIndex(.agents, i), .focusAgent(i)))
        }
        return result
    }()

    /// Every shortcut action as a palette command, in settings order.
    static let paletteCommands = actions.map {
        ShellPaletteCommand(id: $0.id, title: $0.title, group: $0.group, command: $0.command)
    }

    package init(overrides: [String: [String]], prefixEnabled: Bool) {
        self.init(keymap: .herdrDefaults, overrides: overrides, prefixEnabled: prefixEnabled)
    }

    /// `keymap` supplies the Herdr part of the defaults: the Herdr built-in keymap, or a Herdr config during an import.
    private init(keymap: Keymap, overrides: [String: [String]], prefixEnabled: Bool) {
        var issues: [Issue] = []
        func report(_ message: String, _ shortcut: String?) { issues.append(Issue(message: message, shortcut: shortcut)) }
        var prefix = keymap.prefix.normalized
        if let keys = overrides["prefix"] {
            if keys.count == 1, let chord = KeyChord(herdr: keys[0]) {
                prefix = chord.normalized
            } else {
                report("Prefix requires one key combination.", "prefix")
            }
        }
        var rows = [FlockWindowShortcut(
            id: "prefix", title: "Prefix", group: "Windows", sequences: [[prefix]], defaults: [[keymap.prefix.normalized]]
        )]
        let prefixIssue = Self.refusal(prefix)
        if let prefixIssue { report("Prefix: " + prefixIssue, "prefix") }
        let unknown = Set(overrides.keys).subtracting(Self.actions.map(\.id)).subtracting(["prefix"])
        for id in unknown.sorted() { report("Unknown window shortcut: " + id, nil) }

        // Mac conventions yield to direct Herdr keys of shortcuts that keep their defaults.
        let inherited = Self.actions.filter { overrides[$0.id] == nil }.flatMap(\.actions)
        let configuredKeys = Set(inherited.flatMap { keymap.bindings[$0] ?? [] }.compactMap { trigger in
            if case let .direct(key) = trigger { return key.normalized }
            return nil
        })
        let overriddenKeys = Set(Self.actions.flatMap { overrides[$0.id] ?? [] }.compactMap {
            KeyChord(herdr: $0)?.normalized
        })
        // The command palette yields its chord to stored shortcuts, as a Mac convention does.
        let app = ShellKeyBindings.appShortcuts.filter { $0.command != .commandPalette } + [
            (.openSettings, KeyChord(.character(","), modifiers: .cmd)),
            (.copyPlainText, KeyChord(.character("c"), modifiers: [.cmd, .shift])),
        ]
        var claimed: [[KeyChord]: Action] = [:]
        var window: [ShellKeyBindings.WindowBinding] = []
        var shortcuts: [Shortcut] = []
        for action in Self.actions {
            var defaults = app.filter { $0.command == action.command }.map { [$0.chord] }
            // Keep split imports available without adding Herdr prefix sequences to native split navigation.
            let aliases: [HerdrAction]
            if case .focusSplit = action.command, keymap == .herdrDefaults { aliases = [] }
            else { aliases = action.actions }
            for alias in aliases {
                for trigger in keymap.bindings[alias] ?? [] {
                    let sequence = switch trigger {
                    case let .direct(key): [key.normalized]
                    case let .afterPrefix(key): [prefix, key.normalized]
                    }
                    if !defaults.contains(sequence) { defaults.append(sequence) }
                }
            }
            for key in action.conventions where !configuredKeys.contains(key) {
                if overrides[action.id] == nil && overriddenKeys.contains(key) { continue }
                if !defaults.contains([key]) { defaults.append([key]) }
            }
            var sequences = defaults
            if let values = overrides[action.id] {
                let parsed = values.compactMap { Self.decode($0, prefix: prefix) }
                var seen = Set<[KeyChord]>()
                sequences = parsed.filter { seen.insert($0).inserted }
                if sequences.count != values.count {
                    report("\(action.title) has invalid or duplicate shortcuts. Flock skipped those entries.", action.id)
                }
            }
            rows.append(FlockWindowShortcut(
                id: action.id, title: action.title, group: action.group, sequences: sequences, defaults: defaults
            ))
            for sequence in sequences {
                guard sequence.count == 1 || (prefixEnabled && prefixIssue == nil) else { continue }
                if sequence.count == 1, let reason = Self.refusal(sequence[0]) {
                    report(action.title + ": " + reason, action.id)
                    continue
                }
                if let owner = claimed[sequence] {
                    let keys = sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: " ")
                    report("\(keys) runs \(owner.title) and cannot also run \(action.title).", action.id)
                    continue
                }
                claimed[sequence] = action
                window.append(.init(command: action.command, sequence: sequence, title: action.title))
                if let target = action.actions.first {
                    shortcuts.append(Shortcut(sequence: sequence, target: .action(target), origin: .herdr))
                }
            }
        }
        if prefixEnabled, window.contains(where: { $0.sequence.count > 1 }), let owner = claimed[[prefix]] {
            report("\(MacKeyEquivalent(prefix).settingsDescription) starts a sequence and cannot run \(owner.title).", owner.id)
            window.removeAll { $0.sequence == [prefix] }
            shortcuts.removeAll { $0.sequence == [prefix] }
        }
        self.rows = rows
        self.issues = issues
        bindings = ShellKeyBindings(window: window, herdr: ShortcutTable(shortcuts: shortcuts, conflicts: issues.map(\.message)))
    }

    private static func decode(_ text: String, prefix: KeyChord) -> [KeyChord]? {
        let marker = "prefix+"
        if text.hasPrefix(marker) {
            return KeyChord(herdr: String(text.dropFirst(marker.count))).map { [prefix, $0.normalized] }
        }
        return KeyChord(herdr: text).map { [$0.normalized] }
    }

    /// Entries for `FlockShortcutFile.window` that carry over the Herdr config `herdr`: one per shortcut whose Herdr
    /// actions `herdr` binds differently from the Herdr defaults, with the defaults that shortcut would have under
    /// `herdr` (Herdr keys, then app and Mac keys no Herdr key takes), and the prefix when `herdr` changes it.
    package static func entries(importing herdr: Keymap) -> [String: [String]] {
        let defaults = Keymap.herdrDefaults
        let imported = FlockWindowShortcuts(keymap: herdr, overrides: [:], prefixEnabled: true)
        var result: [String: [String]] = [:]
        if herdr.prefix.normalized != defaults.prefix.normalized { result["prefix"] = [herdr.prefix.normalized.description] }
        for action in actions where action.actions.contains(where: { herdr.bindings[$0] != defaults.bindings[$0] }) {
            guard let row = imported.rows.first(where: { $0.id == action.id }) else { continue }
            result[action.id] = imported.encoded(row.sequences, for: row)
        }
        return result
    }

    package func encoded(_ sequences: [[KeyChord]], for row: FlockWindowShortcut) -> [String] {
        sequences.compactMap { sequence in
            guard let last = sequence.last else { return nil }
            return (sequence.count > 1 && !row.isPrefix ? "prefix+" : "") + last.normalized.description
        }
    }

    package func refusal(_ chord: KeyChord, for row: FlockWindowShortcut) -> String? {
        Self.refusal(chord.normalized)
    }

    private static let reserved = Set([
        "cmd+q", "cmd+h", "alt+cmd+h", "cmd+m", "cmd+n", "cmd+tab", "shift+cmd+tab",
        "cmd+space", "cmd+backtick", "shift+cmd+backtick", "ctrl+cmd+f", "alt+cmd+esc",
    ].compactMap(KeyChord.init(herdr:)))

    private static func refusal(_ key: KeyChord) -> String? {
        if key == KeyChord(.character("c"), modifiers: [.cmd, .shift]) { return nil }
        if TextInputPolicy.textInputKeeps(key) {
            return "\(MacKeyEquivalent(key).settingsDescription) types or edits text."
        }
        if reserved.contains(key) {
            return "\(MacKeyEquivalent(key).settingsDescription) is reserved by macOS or the app menu."
        }
        return nil
    }
}
