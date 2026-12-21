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
                                keywords: "keyboard key bindings import reset shortcuts.json config.toml")
    static let pages: [Page] = [
        Page(id: .general, title: "General", symbol: "gearshape"),
        Page(id: .appearance, title: "Appearance", symbol: "paintpalette"),
        Page(id: .statusline, title: "Statusline", symbol: "menubar.rectangle",
             keywords: "status line bar preview separator items icons join text import ccstatusline reset " +
                StatuslineWidget.catalog.map { $0.rawValue.replacingOccurrences(of: "-", with: " ") }.joined(separator: " ")),
        shortcuts,
        Page(id: .notifications, title: "Notifications", symbol: "bell.badge",
             keywords: "alerts show play sound events agent finished needs input hidden visible"),
        Page(id: .agents, title: "Agents", symbol: "person.2",
             keywords: "working directory session live tools"),
        Page(id: .integrations, title: "Integrations", symbol: "puzzlepiece.extension",
             keywords: "command line terminal install uninstall flock cli path"),
    ]

    let terms: [String]

    init(_ query: String = "") {
        terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func matches(_ text: String) -> Bool {
        terms.allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    func results(shortcuts: [String] = [], agents: String = "") -> [Page] {
        Self.pages.filter { page in
            if matches(page.title + " " + page.keywords) { return true }
            if page.id == .shortcuts { return shortcuts.contains { includesShortcut($0) } }
            if page.id == .agents { return matches(page.title + " " + page.keywords + " " + agents) }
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
    case compaction = "Compaction compact while idle time minutes context threshold percentage tokens size used"
    case sidebar = "Sidebar compact terminal rows collapsed dock hidden"
    case usage = "Usage limits pace by working hours days start end"
    case theme = "Theme preset appearance system light dark preview"
    case background = "Window background opacity blur transparency"
    case colors = "Colors system background text accent inline code light dark"
    case fonts = "Fonts body code size line spacing"
    case chat = "Chat bubbles show timestamps steps agent works reading width copy tables markdown spelling predictions while typing"
    case scrolling = "Keyboard scrolling line page step"

    var tab: SettingsTab {
        switch self {
        case .terminal, .windows, .sessions, .menuBar, .compaction, .sidebar, .usage: .general
        case .theme, .background, .colors, .fonts, .chat, .scrolling: .appearance
        }
    }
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
