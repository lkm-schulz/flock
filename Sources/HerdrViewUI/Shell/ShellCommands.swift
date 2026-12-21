import AgentKit
import AppKit
import KeymapKit
import ShellKit
import SwiftUI

/// Menu bar: File, Edit, View, Window, Go and agent items for the focused window.
///
/// The window key monitor runs Flock shortcuts independently of SwiftUI menu refreshes.
public struct ShellCommands: Commands {
    let services: AppServices
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true

    public init(services: AppServices) {
        self.services = services
    }

    public var body: some Commands {
        let bindings = services.shellBindings(prefixEnabled: prefixEnabled)
        ShellMenus(bindings: bindings)
        AgentMenu(bindings: bindings, services: services)
    }
}

/// Agent actions for the focused chat split, titled with the agent of the chat (`Agent` without one).
///
/// Settings items follow `SessionStatus.settings` of the chat: model, effort and mode open the menus of the status line
/// controls, other settings are submenus. Interrupt, compaction and rewind follow the session capabilities: Rewind opens
/// the picker of the agent terminal (`terminalDialogs`), else rewinds to the last prompt (`rewind`). Agent key actions
/// (`AgentKeymap.menuItems`) show only for an integration with a keymap, and only those the session capabilities allow.
private struct AgentMenu: Commands {
    let bindings: ShellKeyBindings
    let services: AppServices
    @FocusedValue(\.windowModel) private var model

    var body: some Commands {
        let chat = model?.focusedChatMenu
        let keymap = services.agentKeymap(for: chat?.agentKind)
        // Without a focused chat, the capability items show disabled.
        let allows = { (capability: AgentCapabilities) in chat?.capabilities.isSuperset(of: capability) ?? true }
        let items = (keymap?.menuItems ?? []).filter { item in item.action.map { allows($0.requiredCapabilities) } ?? true }
        let section = { (section: AgentKeymap.MenuSection) in items.filter { $0.section == section } }
        CommandMenu(chat?.agentName ?? "Agent") {
            settingItem(.model, menu: .model, fallback: "Model", keymap: keymap, chat: chat)
            settingItem(.effort, menu: .effort, fallback: "Effort", keymap: keymap, chat: chat)
            ForEach(section(.settings), id: \.self) { item($0, keymap: keymap) }
            Divider()
            settingItem(.mode, menu: .mode, fallback: "Permission Mode", keymap: nil, chat: chat)
            ForEach(chat?.settings.filter { ![.model, .effort, .mode].contains($0.id) && chat?.choosable($0.id) != nil } ?? []) { setting in
                Menu(setting.label) {
                    ChatControls.settingItems(setting) { action in
                        if case let .setting(id, option) = action { model?.chooseSettingInFocusedChat(id, option: option) }
                    }
                }
            }
            ForEach(section(.modes), id: \.self) { item($0, keymap: keymap) }
            if !section(.actions).isEmpty {
                Divider()
                ForEach(section(.actions), id: \.self) { item($0, keymap: keymap) }
            }
            Divider()
            if chat.map({ $0.capabilities.contains(.sendNow) || ($0.capabilities.contains(.terminalKeys) && keymap?.sendNowSequence != nil) }) ?? true {
                let keys = sendNowShortcuts(keymap: keymap)
                Button("Send Now") { model?.sendNowInFocusedChat() }
                    .keyboardShortcut(shortcut(keys, enabled: chat != nil))
                    .disabled(chat == nil)
            }
            if allows(.interrupt) {
                let keys = WindowKeyDispatcher<String>.reachableSequences(of: .interrupt, chat: services.chatKeymap, bindings: bindings)
                Button("Interrupt") { model?.interruptFocusedChat() }
                    .keyboardShortcut(shortcut(keys, enabled: chat?.isWorking == true))
                    .disabled(!(chat?.isWorking ?? false))
            }
            if allows(.compaction) {
                let keys = agentShortcuts(.slashCommand("compact"), keymap: keymap)
                Button("Compact Conversation") { model?.compactFocusedChat() }
                    .keyboardShortcut(shortcut(keys, enabled: chat != nil))
                    .disabled(chat == nil)
            }
            if allows(.terminalDialogs) || allows(.rewind) {
                Button("Rewind…") { model?.rewindFocusedChat() }
                    .disabled(chat == nil)
            }
            if allows(.rewind) {
                Button("Rewind to Last Prompt…") { model?.rewindFocusedChatToLastPrompt() }
                    .disabled(!(chat?.hasPrompt ?? false))
            }
            if !section(.commands).isEmpty {
                Divider()
                ForEach(section(.commands), id: \.self) { item($0, keymap: keymap) }
            }
        }
    }

    /// "Choose <setting>…": opens the menu of the status line control, labelled with the shortcuts of the action that
    /// `AgentKeymap.settingShortcuts` names for the setting.
    private func settingItem(
        _ id: AgentSettingID, menu: ChatMenu, fallback: String, keymap: AgentKeymap?, chat: AgentMenuState?
    ) -> some View {
        let setting = chat?.settings.first { $0.id == id }
        let shortcuts = keymap.flatMap { keymap in
            keymap.settingShortcuts[id].map { keymap.reachableSequences(named: $0, chat: services.chatKeymap, bindings: bindings) }
        } ?? []
        let enabled = chat?.choosable(id) != nil
        return Button("Choose \(setting?.label ?? fallback)…") {
            model?.performAgentAction(.openMenu(menu))
        }
        .keyboardShortcut(shortcut(shortcuts, enabled: enabled))
        .disabled(!enabled)
    }

    // Even disabled menu equivalents can consume terminal input.
    private func shortcut(_ sequences: [[KeyChord]], enabled: Bool) -> KeyboardShortcut? {
        guard enabled, model?.hasFocusedChat == true, let sequence = sequences.first, sequence.count == 1,
              let chord = sequence.first else { return nil }
        return KeyboardShortcut(MacKeyEquivalent(chord))
    }

    /// Send now: the chat shortcuts, then the agent shortcuts that reach it (`ClaudeKeyRouter` routes `chat:sendNow`).
    private func sendNowShortcuts(keymap: AgentKeymap?) -> [[KeyChord]] {
        let chat = WindowKeyDispatcher<String>.reachableSequences(of: .sendNow, chat: services.chatKeymap, bindings: bindings)
        return chat + agentShortcuts(.sendNow, keymap: keymap)
    }

    private func agentShortcuts(_ action: AgentKeyAction, keymap: AgentKeymap?) -> [[KeyChord]] {
        guard let keymap else { return [] }
        let names = Set(keymap.routing.filter { $0.action == action }.map(\.name))
        return names.sorted().flatMap { keymap.reachableSequences(named: $0, chat: services.chatKeymap, bindings: bindings) }
    }

    private func item(_ item: AgentKeymap.MenuItem, keymap: AgentKeymap?) -> some View {
        let reachable = keymap?.reachableSequences(named: item.name, chat: services.chatKeymap, bindings: bindings) ?? []
        let enabled = item.action != nil && model?.hasFocusedChat == true
        return Button(item.title) {
            if let action = item.action { model?.performAgentAction(action, named: item.name) }
        }
        .keyboardShortcut(shortcut(reachable, enabled: enabled))
        .disabled(!enabled)
    }
}

extension AgentKeymap {
    /// Routing sequences of `name` that reach the action in a focused agent chat (`WindowKeyDispatcher` policy):
    /// not shadowed by a chat binding, an earlier agent binding, a Herdr chord or Command.
    func reachableSequences(named name: String, chat: ChatKeymap, bindings: ShellKeyBindings) -> [[KeyChord]] {
        WindowKeyDispatcher.reachableSequences(
            of: name, among: sequences(named: name), chat: chat, agent: matcher(), bindings: bindings
        )
    }
}

private struct ShellMenus: Commands {
    let bindings: ShellKeyBindings
    @FocusedValue(\.windowModel) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage(PreferenceKey.confirmArchive) private var confirmArchive = true
    @AppStorage(PreferenceKey.compactTerminalRows) private var compactTerminalRows = false

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: SettingsView.windowID) }
                .keyboardShortcut(bindings.nativeSessions ? bindings.shortcut(for: .openSettings) : KeyboardShortcut(","))
        }
        // Replaces Close (⌘W) and the document Save items: ⌘W closes a split, as in Ghostty.
        CommandGroup(replacing: .saveItem) {
            // Other windows (Settings) have no window model; ⌘W closes them as usual.
            Button {
                if let model { model.perform(.closeSplit) } else { NSApp.keyWindow?.performClose(nil) }
            } label: {
                Text(model == nil ? "Close" : "Close Split")
            }
            .keyboardShortcut(model == nil ? KeyboardShortcut("w") : bindings.shortcut(for: .closeSplit))
            if bindings.nativeSessions { item("Close Window", .closeWindow) }
        }
        CommandGroup(after: .pasteboard) {
            Button("Copy as Plain Text", action: PlainTextCopy.perform)
                .keyboardShortcut(bindings.nativeSessions
                    ? bindings.shortcut(for: .copyPlainText) : KeyboardShortcut("c", modifiers: [.command, .shift]))
        }
        CommandGroup(after: .newItem) {
            item(bindings.nativeSessions ? "New Session…" : "New Tab", .newTab)
            item("New Workspace", .newWorkspace)
            if bindings.nativeSessions { item("Reopen Last Archived Session", .reopenSession) }
            Divider()
            item(bindings.nativeSessions ? "Rename Session…" : "Rename Pane…", .renamePane)
            if !bindings.nativeSessions { item("Rename Tab…", .renameTab) }
            item("Rename Workspace…", .renameWorkspace)
            Divider()
            let archiveTitle = confirmArchive ? "Archive Session…" : "Archive Session"
            item(bindings.nativeSessions ? archiveTitle : "Close Pane…", .closePane)
            if !bindings.nativeSessions { item("Close Tab…", .closeTab) }
            item("Close Workspace…", .closeWorkspace)
            Divider()
            item(bindings.nativeSessions ? "Move Session Up" : "Move Tab Up", .moveTab(offset: -1))
            item(bindings.nativeSessions ? "Move Session Down" : "Move Tab Down", .moveTab(offset: 1))
            item("Move Workspace Up", .moveWorkspace(offset: -1))
            item("Move Workspace Down", .moveWorkspace(offset: 1))
            Divider()
            item("Open in Terminal", .openInTerminal)
            if !bindings.nativeSessions { item("Focus in Herdr", .focusInHerdr) }
        }
        CommandGroup(after: .sidebar) {
            if bindings.nativeSessions { item("Toggle Sidebar", .toggleSidebar) }
            Toggle("Compact Terminal Rows", isOn: $compactTerminalRows)
            Divider()
            if !bindings.nativeSessions { item("Toggle Chat and Terminal", .toggleChatTerminal) }
            item("Zoom Split", .toggleZoom)
            Divider()
            if bindings.nativeSessions {
                item("New Terminal in Split", .herdrSplit(.right))
            } else {
                item("Split Herdr Pane Right", .herdrSplit(.right))
                item("Split Herdr Pane Down", .herdrSplit(.down))
            }
        }
        CommandGroup(before: .windowArrangement) {
            item("New Split", .newSplit)
            item("Next Split", .focusSplit(offset: 1))
            item("Previous Split", .focusSplit(offset: -1))
            Divider()
        }
        // The app prints nothing; ⌘P switches panes (`ShellKeyBindings.appShortcuts`).
        CommandGroup(replacing: .printItem) {}
        CommandMenu("Go") {
            item(bindings.nativeSessions ? "Switch to Session…" : "Switch to Pane…", .quickSwitch)
            Divider()
            if bindings.nativeSessions {
                item("Find in Chat…", .findInChat)
                item("Find Next", .findNext)
                item("Find Previous", .findPrevious)
                item("Search All Chats…", .searchMessages)
                Divider()
                item("Cycle Recent Sessions", .cycleRecentSession(offset: 1))
                item("Cycle Recent Sessions in Reverse", .cycleRecentSession(offset: -1))
                Divider()
            }
            item("Next Waiting Agent", .selectWaitingAgent)
            Divider()
            item("Next Agent", .selectAgent(offset: 1))
            item("Previous Agent", .selectAgent(offset: -1))
            if bindings.nativeSessions {
                indexed("Agent in Current Workspace", 9, ShellCommand.selectWorkspaceAgentIndex)
            }
            indexed(bindings.nativeSessions ? "Agent Across Workspaces" : "Agent", 9, ShellCommand.selectAgentIndex)
            Divider()
            item(bindings.nativeSessions ? "Next Session" : "Next Tab", .selectTab(offset: 1))
            item(bindings.nativeSessions ? "Previous Session" : "Previous Tab", .selectTab(offset: -1))
            indexed(bindings.nativeSessions ? "Session" : "Tab", 9, ShellCommand.selectTabIndex)
            Divider()
            item("Next Workspace", .selectWorkspace(offset: 1))
            item("Previous Workspace", .selectWorkspace(offset: -1))
            indexed("Workspace", 9, ShellCommand.selectWorkspaceIndex)
        }
    }

    /// Menu item running `command` in the focused window.
    private func item(_ title: String, _ command: ShellCommand) -> some View {
        Button(title) { model?.perform(command) }
            .disabled(!(model?.isEnabled(command) ?? false))
            .keyboardShortcut(bindings.shortcut(for: command))
    }

    private func indexed(_ noun: String, _ count: Int, _ command: @escaping (Int) -> ShellCommand) -> some View {
        Menu(noun) {
            ForEach(1...count, id: \.self) { index in
                item("\(noun) \(index)", command(index))
            }
        }
    }
}

extension ShellKeyBindings {
    func shortcut(for command: ShellCommand) -> KeyboardShortcut? {
        menuKeyEquivalent(for: command).map(KeyboardShortcut.init)
    }
}

extension KeyboardShortcut {
    init(_ equivalent: MacKeyEquivalent) {
        var modifiers: EventModifiers = []
        if equivalent.modifiers.contains(.command) { modifiers.insert(.command) }
        if equivalent.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if equivalent.modifiers.contains(.option) { modifiers.insert(.option) }
        if equivalent.modifiers.contains(.control) { modifiers.insert(.control) }
        self.init(KeyEquivalent(equivalent.character), modifiers: modifiers)
    }
}
