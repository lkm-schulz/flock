import AgentKit
import KeymapKit
import ShellKit
import SwiftUI

/// Read-only list of the active key bindings: fixed app shortcuts, the `ShortcutPolicy` shortcuts of the Herdr config,
/// then the chat key bindings and the bindings of every agent keymap (`AppServices.agentKeymap(for:)`), each marked by whether it runs in the app.
struct ShortcutsSettings: View {
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    private struct Row: Identifiable {
        let id: String
        let action: String
        let keys: String
        let source: String
        let inApp: Bool
        let help: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(rows) {
                TableColumn("Action", value: \.action)
                TableColumn("Keys", value: \.keys)
                TableColumn("Source", value: \.source).width(140)
                TableColumn("In App") { row in
                    Image(systemName: row.inApp ? "checkmark" : "minus")
                        .foregroundStyle(row.inApp ? .primary : .tertiary)
                        .help(row.help)
                }
                .width(50)
            }
            Group {
                if !conflicts.isEmpty {
                    Label(conflicts.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if let problem = services.keymapProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if let source = services.keymaps as? FileKeymapSource {
                    let file = (source.configURL.path as NSString).abbreviatingWithTildeInPath
                    Text("Edit shortcuts in \(file). Changes apply automatically.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Edit shortcuts in ~/.config/herdr/config.toml. Changes apply automatically.")
                        .foregroundStyle(.secondary)
                }
                ForEach(agentKeymaps, id: \.kind) { agent in
                    let file = (agent.keymap.configPath as NSString).lastPathComponent
                    if let problem = services.agentKeymapProblems[agent.kind] {
                        Label("\(agent.name) \(file): \(problem)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Edit \(agent.name) bindings in \(agent.keymap.configPath); chat splits follow changes.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
            .textSelection(.enabled)
        }
        .padding()
        .frame(minHeight: 420)
    }

    private var nativeSessions: Bool { services.makeSessionWindow != nil }
    private var bindingSource: String { nativeSessions ? "Flock" : "Herdr" }
    private var keymap: Keymap { services.keymap ?? .herdrDefaults }
    private var bindings: ShellKeyBindings {
        ShellKeyBindings(keymap: keymap, prefixEnabled: prefixEnabled, nativeSessions: nativeSessions)
    }
    private var conflicts: [String] { bindings.herdr.conflicts }

    private var rows: [Row] {
        let shortcuts = bindings.activeAppShortcuts
        var commands: [ShellCommand] = []
        for shortcut in shortcuts where !commands.contains(shortcut.command) {
            commands.append(shortcut.command)
        }
        let app = commands.map { command in
            Row(
                id: "app.\(command)", action: Self.name(command),
                keys: shortcuts.filter { $0.command == command }
                    .map { MacKeyEquivalent($0.chord).settingsDescription }.joined(separator: "   "),
                source: "App", inApp: true, help: shortcutHelp(inApp: true)
            )
        }
        let inApp = Set(bindings.herdr.shortcuts.map(\.target))
        let table = ShortcutPolicy.default.shortcuts(for: keymap)
        var targets: [ShortcutTarget] = []
        for shortcut in table.shortcuts where !targets.contains(shortcut.target) { targets.append(shortcut.target) }
        let herdr = targets.map { target in
            Row(
                id: "herdr.\(target)",
                action: target.title,
                keys: table.shortcuts(for: target).map { $0.sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", ") }
                    .joined(separator: "   "),
                source: bindingSource,
                inApp: inApp.contains(target),
                help: shortcutHelp(inApp: inApp.contains(target))
            )
        }
        let prefix = Row(
            id: "herdr.prefix", action: "Prefix", keys: MacKeyEquivalent(keymap.prefix).settingsDescription, source: bindingSource,
            inApp: prefixEnabled, help: shortcutHelp(inApp: prefixEnabled)
        )
        return app + [prefix] + herdr + chatRows + agentKeymaps.flatMap(agentRows)
    }

    /// One row per chat action binding (Settings › Chat Keys); "In App" = not taken by a Herdr shortcut.
    private var chatRows: [Row] {
        let chat = services.chatKeymap
        return ChatKeyAction.allCases.flatMap { action in
            let reachable = WindowKeyDispatcher<String>.reachableSequences(of: action, chat: chat, bindings: bindings)
            return chat.sequences(for: action).map { sequence in
                let inApp = reachable.contains(sequence)
                return Row(
                    id: "chat.\(action.rawValue).\(sequence)", action: action.title,
                    keys: sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", "), source: "Chat",
                    inApp: inApp, help: inApp ? "Runs in chat splits" : "Taken by a window or Command shortcut"
                )
            }
        }
    }

    /// Integrations that mirror an agent keymap, in registration order.
    private var agentKeymaps: [(kind: AgentKind, name: String, keymap: AgentKeymap)] {
        services.agents.kinds.compactMap { kind in
            guard let keymap = services.agentKeymap(for: kind) else { return nil }
            return (kind, services.agents.integration(for: kind)?.displayName ?? kind.rawValue, keymap)
        }
    }

    /// One row per binding; "In App" = the sequence reaches the action in a focused chat split
    /// (`WindowKeyDispatcher.reachableSequences`).
    private func agentRows(_ agent: (kind: AgentKind, name: String, keymap: AgentKeymap)) -> [Row] {
        var reachable: [String: [[KeyChord]]] = [:]
        return agent.keymap.bindings.map { binding in
            let sequences = reachable[binding.name] ?? agent.keymap.reachableSequences(
                named: binding.name, chat: services.chatKeymap, bindings: bindings
            )
            reachable[binding.name] = sequences
            let inApp = binding.isActive && sequences.contains(binding.sequence)
            return Row(
                id: "\(agent.kind.rawValue).\(binding.context).\(binding.sequence)",
                action: binding.name,
                keys: binding.sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", "),
                source: "\(agent.name) \(binding.context)",
                inApp: inApp,
                help: inApp ? "Runs in chat splits" : "\(agent.name) terminal only, or taken by a window or Command shortcut"
            )
        }
    }

    private func shortcutHelp(inApp: Bool) -> String {
        if nativeSessions { return inApp ? "Runs in Flock" : "Unavailable in Flock" }
        return inApp ? "Runs in Flock" : "Herdr terminal only"
    }

    private static func name(_ command: ShellCommand) -> String {
        switch command {
        case .newSplit: "New Split"
        case .closeSplit: "Close Split"
        case .focusSplit(offset: 1): "Next Split"
        case .focusSplit: "Previous Split"
        case .toggleZoom: "Zoom Split"
        case .toggleChatTerminal: "Toggle Chat and Terminal"
        case .quickSwitch: "Switch to Pane"
        case .commandPalette: "Command Palette"
        default: "\(command)"
        }
    }
}
