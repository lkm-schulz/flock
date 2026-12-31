import AgentKit
import Foundation
import HerdrKit
import KeymapKit
import ShellKit

/// A palette row with the effect of choosing it.
@MainActor
struct WindowPaletteCommand {
    let row: PaletteCommand
    let run: (WindowModel) -> Void
}

/// Commands of the command palette in one window: the actions of the menu bar, those that cannot run now with the reason.
extension WindowModel {
    /// Agent commands of the focused chat, the shell commands, then the Settings pages and sections.
    var paletteCommands: [WindowPaletteCommand] {
        let prefixEnabled = UserDefaults.standard.object(forKey: PreferenceKey.herdrPrefixEnabled) as? Bool ?? true
        let bindings = services.shellBindings(prefixEnabled: prefixEnabled)
        let shell = ShellPaletteCommand.all(nativeSessions: sessions != nil).map { item in
            WindowPaletteCommand(
                row: PaletteCommand(
                    id: item.id, title: item.title, group: item.group,
                    // The menu holds ⌘, itself outside Flock.
                    keys: bindings.keysDescription(for: item.command) ?? (item.command == .openSettings && sessions == nil ? "⌘," : nil),
                    unavailable: isEnabled(item.command) ? missingTarget(of: item.command) : unavailableReason(item.command)
                ),
                run: { $0.perform(item.command) }
            )
        }
        let compactRows = WindowPaletteCommand(
            row: PaletteCommand(id: "compact_terminal_rows", title: "Toggle Compact Terminal Rows", group: "Windows")
        ) { _ in
            let defaults = UserDefaults.standard
            defaults.set(!defaults.bool(forKey: PreferenceKey.compactTerminalRows), forKey: PreferenceKey.compactTerminalRows)
        }
        return agentCommands(bindings: bindings) + shell + [compactRows] + settingsCommands
    }

    /// Why an enabled navigation command would change nothing. The menu keeps such items enabled.
    private func missingTarget(of command: ShellCommand) -> String? {
        let nav = visibleNavigator, launcher = arrangement.focusedSplit.launcherWorkspace
        func leads(to pane: PaneID?) -> Bool { pane != nil && pane != focusedPane }
        switch command {
        case .focusSplit: return arrangement.splits.count > 1 ? nil : "Only one split"
        case let .selectWorkspace(offset):
            let target = nav.workspace(offset: offset, from: focusedPane)
            return target != nil && target != focusedWorkspace ? nil : "No other workspaces"
        case let .selectTab(offset):
            let target = nav.tab(offset: offset, from: focusedPane)
            return target != nil && target != focusedPane.flatMap(services.session.snapshot.pane)?.tabID ? nil : "No other tabs"
        case let .selectAgent(offset):
            return leads(to: nav.agentPane(offset: offset, from: focusedPane, launcher: launcher)) ? nil : "No other agents"
        case let .cycleSession(scope, offset):
            return leads(to: nav.cycle(scope, offset: offset, from: focusedPane, launcher: launcher))
                ? nil : scope.agentsOnly ? "No other agents" : "No other sessions"
        case .selectWaitingAgent:
            let target = nav.agentPane(offset: 1, from: focusedPane, launcher: launcher) { activity(of: $0) == .waitingOnUser }
            return leads(to: target) ? nil : "No agent waiting"
        default: return nil
        }
    }

    /// Every Settings page and, in Flock, every section of a page.
    private var settingsCommands: [WindowPaletteCommand] {
        func command(_ id: String, _ title: String, keywords: String, target: SettingsTarget) -> WindowPaletteCommand {
            WindowPaletteCommand(row: PaletteCommand(id: "settings.\(id)", title: title, group: "Settings", keywords: keywords)) {
                $0.services.settingsTarget = target
                $0.openSettings()
            }
        }
        let pages = sessions == nil ? SettingsSearch.herdrPages : SettingsSearch.pages + services.additionalSettingsPages
        return pages.flatMap { page in
            let sections = SettingsGroup.allCases.filter { $0.tab == page.id }
            let groups = sessions == nil ? [] : sections
            // Without section rows, the page row carries the names of the settings that HerdrView has.
            let names = sessions == nil ? sections.filter { ![.menuBar, .generation, .compaction].contains($0) }.map(\.rawValue) : []
            let keywords = ([page.keywords] + names).joined(separator: " ")
            return [command(page.id.rawValue, page.title, keywords: keywords, target: SettingsTarget(tab: page.id))]
                + groups.map { group in
                    command(
                        "\(page.id.rawValue).\(group)", "\(page.title) › \(group.title)", keywords: group.rawValue,
                        target: SettingsTarget(tab: page.id, group: group)
                    )
                }
        }
    }

    /// What `isEnabled` misses for `command`, as shown on its palette row.
    private func unavailableReason(_ command: ShellCommand) -> String {
        let noSelection = sessions == nil ? "No pane selected" : "No session selected"
        switch command {
        case .newTab, .renameWorkspace, .closeWorkspace, .toggleWorkspaceCollapse, .cycleSession: return "No workspace selected"
        case let .moveWorkspace(offset):
            return focusedWorkspace == nil ? "No workspace selected" : offset < 0 ? "Already at the top" : "Already at the bottom"
        case let .moveTab(offset):
            return focusedTarget(.tab) == nil ? noSelection : offset < 0 ? "Already at the top" : "Already at the bottom"
        case .resetFontSizes: return "Already at the default size"
        case let .resizeFonts(points): return points > 0 ? "Already at the largest size" : "Already at the smallest size"
        case .toggleAllWorkspacesCollapse: return "No workspaces"
        case .cycleRecentSession: return "No other sessions"
        case .findInChat: return "No chat selected"
        case .findNext, .findPrevious: return "No current search"
        case .generateSessionTitle: return focusedPane == nil ? noSelection : "No title to generate yet"
        case .copySessionID: return focusedPane == nil ? noSelection : "No session ID yet"
        case .reopenSession: return "No archived sessions"
        case .toggleZoom: return "Only one split"
        case .toggleChatTerminal: return "No agent selected"
        default: return noSelection
        }
    }

    /// Mirrors the agent menu (`AgentMenu`): capabilities the chat lacks list nothing; without a focused chat, the
    /// common items are listed as unavailable.
    private func agentCommands(bindings: ShellKeyBindings) -> [WindowPaletteCommand] {
        guard let chat = focusedChatMenu else {
            let common = [
                ("choose.model", "Choose Model"), ("choose.effort", "Choose Effort"), ("choose.mode", "Choose Permission Mode"),
                ("sendNow", "Send Now"), ("interrupt", "Interrupt"), ("compact", "Compact Conversation"), ("rewind", "Rewind"),
                ("rewindLastPrompt", "Rewind to Last Prompt"),
            ]
            return common.map { id, title in
                WindowPaletteCommand(
                    row: PaletteCommand(id: "agent.\(id)", title: title, group: "Agent", unavailable: "No chat selected"),
                    run: { _ in }
                )
            }
        }
        let keymap = services.agentKeymap(for: chat.agentKind)
        let chatKeymap = services.chatKeymap
        let allows = { (capability: AgentCapabilities) in chat.capabilities.isSuperset(of: capability) }
        var commands: [WindowPaletteCommand] = []
        func add(
            _ id: String, _ title: String, _ sequences: [[KeyChord]], unavailable: String? = nil,
            _ run: @escaping (WindowModel) -> Void
        ) {
            let keys = sequences.first.map { $0.map { MacKeyEquivalent($0).description }.joined(separator: " ") }
            commands.append(WindowPaletteCommand(
                row: PaletteCommand(id: "agent.\(id)", title: title, group: chat.agentName, keys: keys, unavailable: unavailable), run: run
            ))
        }
        let settings: [(AgentSettingID, ChatMenu, String)] = [
            (.model, .model, "Model"), (.effort, .effort, "Effort"), (.mode, .mode, "Permission Mode"),
        ]
        for (id, menu, fallback) in settings {
            let label = chat.settings.first { $0.id == id }?.label ?? fallback
            let keys = keymap?.settingShortcuts[id].flatMap {
                keymap?.reachableSequences(named: $0, chat: chatKeymap, bindings: bindings)
            }
            let reason = chat.choosable(id) == nil ? "No options in this chat" : nil
            add("choose.\(id.rawValue)", "Choose \(label)", keys ?? [], unavailable: reason) {
                $0.performAgentAction(.openMenu(menu))
            }
        }
        if allows(.sendNow) || (allows(.terminalKeys) && keymap?.sendNowSequence != nil) {
            add("sendNow", "Send Now", services.sendNowShortcuts(keymap: keymap, bindings: bindings)) { $0.sendNowInFocusedChat() }
        }
        if allows(.interrupt) {
            let keys = WindowKeyDispatcher<String>.reachableSequences(of: .interrupt, chat: chatKeymap, bindings: bindings)
            add("interrupt", "Interrupt", keys, unavailable: chat.isWorking ? nil : "Agent is idle") { $0.interruptFocusedChat() }
        }
        if allows(.compaction) {
            let keys = keymap?.reachableSequences(running: .slashCommand("compact"), chat: chatKeymap, bindings: bindings)
            add("compact", "Compact Conversation", keys ?? []) { $0.compactFocusedChat() }
        }
        if allows(.terminalDialogs) || allows(.rewind) {
            add("rewind", "Rewind", [], unavailable: chat.isWorking ? "Agent is working" : nil) { $0.rewindFocusedChat() }
        }
        if allows(.rewind) {
            add("rewindLastPrompt", "Rewind to Last Prompt", [], unavailable: chat.hasPrompt ? nil : "No prompt yet") { $0.rewindFocusedChatToLastPrompt() }
        }
        // Slash commands (section `commands`) belong to the prompt.
        for item in keymap?.menuItems ?? [] where item.section != .commands {
            guard let action = item.action, allows(action.requiredCapabilities) else { continue }
            let keys = keymap?.reachableSequences(named: item.name, chat: chatKeymap, bindings: bindings)
            add("key.\(item.name)", item.title, keys ?? []) { $0.performAgentAction(action, named: item.name) }
        }
        return commands
    }
}

extension AppServices {
    /// Send now: the chat shortcuts, then the agent shortcuts that reach it (`ClaudeKeyRouter` routes `chat:sendNow`).
    func sendNowShortcuts(keymap: AgentKeymap?, bindings: ShellKeyBindings) -> [[KeyChord]] {
        WindowKeyDispatcher<String>.reachableSequences(of: .sendNow, chat: chatKeymap, bindings: bindings)
            + (keymap?.reachableSequences(running: .sendNow, chat: chatKeymap, bindings: bindings) ?? [])
    }
}
