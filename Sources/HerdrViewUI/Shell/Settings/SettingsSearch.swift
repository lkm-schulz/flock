import ShellKit
import StatuslineKit
import SwiftUI

struct SettingsSearch {
    struct Page: Identifiable {
        let id: SettingsTab
        let title: String
        let symbol: String
        var keywords = ""
    }

    static let shortcuts = Page(id: .shortcuts, title: "Shortcuts", symbol: "keyboard",
                                keywords: "keyboard key bindings import reset shortcuts.json")
    static let storage = Page(id: .storage, title: "Storage", symbol: "internaldrive",
                              keywords: "attachments images pasted files folder show in finder size space reclaimable clean up cleanup delete automatically inactive chats retention")
    static let pages: [Page] = [
        Page(id: .general, title: "General", symbol: "gearshape"),
        Page(id: .appearance, title: "Appearance", symbol: "paintpalette"),
        Page(id: .statusline, title: "Statusline", symbol: "menubar.rectangle",
             keywords: "status line bar preview separator items icons join text import ccstatusline reset " +
                StatuslineWidget.catalog.map { $0.rawValue.replacingOccurrences(of: "-", with: " ") }.joined(separator: " ")),
        shortcuts,
        Page(id: .notifications, title: "Notifications", symbol: "bell.badge",
             keywords: "alerts show play sound events agent finished needs input hidden visible"),
        Page(id: .integrations, title: "Integrations", symbol: "puzzlepiece.extension",
             keywords: "command line terminal install uninstall flock cli path"),
    ]

    /// Pages of Settings without the Flock layout, which has no sections to search.
    static let herdrPages = pages + [
        Page(id: .chatKeys, title: "Chat Keys", symbol: "text.bubble", keywords: "keyboard shortcuts prompt"),
    ]

    let terms: [String]

    init(_ query: String = "") {
        terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func matches(_ text: String) -> Bool {
        terms.allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    func results(shortcuts: [String] = [], additionalPages: [Page] = []) -> [Page] {
        (Self.pages + additionalPages).filter { page in
            if matches(page.title + " " + page.keywords) { return true }
            if page.id == .shortcuts { return shortcuts.contains { includesShortcut($0) } }
            return SettingsGroup.allCases.contains { $0.tab == page.id && includes($0) }
        }
    }

    var filtersShortcuts: Bool {
        !matches(Self.shortcuts.title + " " + Self.shortcuts.keywords)
    }

    func includesShortcut(_ name: String) -> Bool {
        matches(Self.shortcuts.title + " " + name)
    }

    func includes(_ group: SettingsGroup) -> Bool {
        guard !terms.isEmpty else { return true }
        let title = Self.pages.first { $0.id == group.tab }?.title ?? ""
        return matches(title + " " + group.rawValue)
    }
}

package enum SettingsGroup: String, CaseIterable {
    case terminal = "Open in terminal app Ghostty custom command directory"
    case windows = "Windows prefix key sequences dim unfocused splits pane shown in another split switch"
    case sessions = "Sessions confirm before archiving archive confirmation mark finished agents as seen read delay seconds"
    case menuBar = "Show Flock in the menu bar session display activity only by workspace"
    case generation = "On-device AI Apple Intelligence session activity previews summaries automatic titles battery low power mode attention inbox workspace digest catch me up tools prompt cleanup"
    case compaction = "Compaction compact while idle time minutes context threshold percentage tokens size used"
    case sidebar = "Sidebar compact terminal rows collapsed dock hidden expand on switch display duration seconds"
    case usage = "Usage limits pace by working hours days start end"
    case theme = "Theme preset appearance system light dark preview"
    case background = "Window background opacity blur transparency"
    case colors = "Colors system background text accent inline code light dark"
    case motion = "Motion use playful animations archive archiving poof effect"
    case fonts = "Fonts body code size line spacing"
    case chat = "Chat bubbles show timestamps expand steps in active turn agent works indentation guides line beside expanded reading width copy tables markdown spelling predictions while typing"
    case scrolling = "Keyboard scrolling line page step"

    /// Heading of the section. As a search query, the title finds this section only.
    var title: String {
        switch self {
        case .terminal: "Open in Terminal"
        case .windows: "Windows"
        case .sessions: "Sessions"
        case .menuBar: "Menu Bar"
        case .generation: "On-Device AI"
        case .compaction: "Compaction"
        case .sidebar: "Sidebar"
        case .usage: "Usage Limits"
        case .theme: "Theme"
        case .background: "Window Background"
        case .colors: "Colors"
        case .motion: "Motion"
        case .fonts: "Fonts"
        case .chat: "Chat"
        case .scrolling: "Keyboard Scrolling"
        }
    }

    var tab: SettingsTab {
        switch self {
        case .terminal, .windows, .sessions, .menuBar, .generation, .compaction, .usage: .general
        case .theme, .background, .colors, .motion, .fonts, .sidebar, .chat, .scrolling: .appearance
        }
    }
}

/// Page or section the Settings window shows next (`AppServices.settingsTarget`).
struct SettingsTarget: Hashable {
    let tab: SettingsTab
    var group: SettingsGroup?
}

extension EnvironmentValues {
    @Entry var settingsSearch = SettingsSearch()
}

private struct SearchableSettingsGroup: ViewModifier {
    @Environment(\.settingsSearch) private var search
    let group: SettingsGroup

    func body(content: Content) -> some View {
        if search.includes(group) { content }
    }
}

extension View {
    package func settingsGroup(_ group: SettingsGroup) -> some View {
        modifier(SearchableSettingsGroup(group: group))
    }
}
