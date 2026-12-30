import AgentKit
import ShellKit
import SwiftUI

/// Session actions and the menu entries of the status line controls. Each session setting (`SessionStatus.settings`)
/// and the conversation (compact, clear) are menus of their status line items.
@MainActor enum ChatControls {
    enum Action: Hashable {
        /// Sets a setting to the option with this id.
        case setting(AgentSettingID, String)
        case command(SlashCommand)
    }

    /// Symbol of a setting value by its meaning; core targets name no symbols.
    nonisolated static func symbol(_ style: SettingStyle) -> String {
        switch style {
        case .standard: "hand.raised"
        case .autoEdit: "pencil.and.list.clipboard"
        case .plan: "list.bullet.clipboard"
        case .automatic: "wand.and.stars"
        case .denyUnapproved: "bell.slash"
        case .unrestricted: "exclamationmark.shield"
        case .readOnly: "eye"
        }
    }

    /// Setting a key binding opens as a menu (`chatMenuAnchor`).
    nonisolated static func setting(of menu: ChatMenu) -> AgentSettingID {
        switch menu {
        case .model: .model
        case .effort: .effort
        case .mode: .mode
        }
    }

    /// Options of `setting` the menu offers, each with whether it is the current value and its symbol. Options show
    /// a check only when the current value is one of them (a model id outside the aliases marks none), and a symbol
    /// only when some option has a style besides `standard`.
    static func entries(_ setting: AgentSetting) -> [Entry] {
        let markable = setting.currentOption != nil
        let styled = setting.options.contains { $0.style != .standard }
        return setting.options.filter(\.isSelectable).map { option in
            (option, markable ? option.id == setting.current : nil, styled ? symbol(option.style) : nil)
        }
    }

    typealias Entry = (option: SettingOption, checked: Bool?, symbol: String?)

    /// `entries` split into the top level of the menu and its Other submenu (`SettingOption.isSecondary`); without
    /// primary options every entry stays at the top level.
    static func groupedEntries(_ setting: AgentSetting) -> (primary: [Entry], other: [Entry]) {
        let all = entries(setting)
        let primary: [Entry] = all.filter { !$0.option.isSecondary }
        guard !primary.isEmpty else { return (all, []) }
        let other: [Entry] = all.filter { $0.option.isSecondary }
        return (primary, other)
    }

    static func cacheWarning(_ setting: AgentSetting) -> String? {
        guard setting.mayInvalidatePromptCache == true else { return nil }
        return "Changing effort may invalidate the prompt cache"
    }

    /// Entries of the menu of `setting`.
    @ViewBuilder static func settingItems(_ setting: AgentSetting, perform: @escaping (Action) -> Void) -> some View {
        let groups = groupedEntries(setting)
        if let warning = cacheWarning(setting) {
            Label(warning, systemImage: "exclamationmark.triangle")
            Divider()
        }
        entryItems(groups.primary, setting: setting.id, perform: perform)
        if !groups.other.isEmpty {
            Menu("Other") { entryItems(groups.other, setting: setting.id, perform: perform) }
        }
    }

    @ViewBuilder private static func entryItems(
        _ entries: [Entry], setting: AgentSettingID, perform: @escaping (Action) -> Void
    ) -> some View {
        ForEach(entries, id: \.option.id) { entry in
            let action = Action.setting(setting, entry.option.id)
            if let checked = entry.checked {
                Toggle(isOn: Binding { checked } set: { _ in perform(action) }) {
                    if let symbol = entry.symbol { Label(entry.option.label, systemImage: symbol) } else { Text(entry.option.label) }
                }
            } else {
                Button { perform(action) } label: {
                    if let symbol = entry.symbol { Label(entry.option.label, systemImage: symbol) } else { Text(entry.option.label) }
                }
            }
        }
    }

    /// Entries of the conversation menu.
    @ViewBuilder static func conversationItems(canCompact: Bool, perform: @escaping (Action) -> Void) -> some View {
        if canCompact {
            Button("Compact Conversation", systemImage: "rectangle.compress.vertical") {
                perform(.command(SlashCommand("compact")))
            }
        }
        Button("Clear Conversation…", systemImage: "trash") { perform(.command(SlashCommand("clear"))) }
    }
}
