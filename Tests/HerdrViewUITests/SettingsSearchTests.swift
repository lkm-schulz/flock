@testable import HerdrViewUI
import ShellKit
import Testing

struct SettingsSearchTests {
    @Test func matchesWordsWithinOneSection() {
        let query = SettingsSearch("  BLUR  background ")
        #expect(query.results().map(\.id) == [.appearance])
        #expect(query.includes(.background))
        #expect(SettingsSearch("expand sidebar").results().map(\.id) == [.appearance])
        #expect(SettingsSearch("display duration").results().map(\.id) == [.appearance])
        #expect(SettingsSearch("use playful animations").results().map(\.id) == [.appearance])
        #expect(SettingsSearch("archive poof").includes(.motion))
        #expect(SettingsSearch("step guide line").includes(.chat))
        #expect(SettingsSearch("Expand steps in active turn").includes(.chat))
        #expect(SettingsSearch("Show step indentation guides").includes(.chat))
        #expect(!query.includes(.colors))
        #expect(SettingsSearch("blur spelling").results().isEmpty)
        #expect(SettingsSearch("   ").results().count == SettingsSearch.pages.count)
    }

    @Test func searchesInjectedSettingsAndWidgetNames() {
        #expect(SettingsSearch("confirm archive").results().map(\.id) == [.general])
        #expect(SettingsSearch("working hours").results().map(\.id) == [.general])
        let agents = [SettingsSearch.Page(id: .claude, title: "Claude Code", symbol: "", keywords: "MCP Servers Auto-compact window"),
                      SettingsSearch.Page(id: .codex, title: "Codex", symbol: "", keywords: "MCP Servers")]
        #expect(SettingsSearch("mcp").results(additionalPages: agents).map(\.id) == [.claude, .codex])
        #expect(SettingsSearch("auto-compact").results(additionalPages: agents).map(\.id) == [.claude])
        let storage = SettingsSearch("attachment cleanup")
        #expect(storage.results().isEmpty)
        #expect(storage.results(additionalPages: [SettingsSearch.storage]).map(\.id) == [.storage])
        #expect(SettingsSearch("git branch").results().map(\.id) == [.statusline])
    }

    @Test(arguments: SettingsGroup.allCases) func sectionTitleFindsOnlyItsSection(group: SettingsGroup) {
        let search = SettingsSearch(group.title)
        #expect(SettingsGroup.allCases.filter { $0.tab == group.tab && search.includes($0) } == [group])
        #expect(search.results().contains { $0.id == group.tab })
    }

    @Test func shortcutsSearchMatchesOneActionAtATime() {
        let actions = ["Windows Close Split", "Sessions Rename Session"]
        #expect(SettingsSearch("split close").results(shortcuts: actions).map(\.id) == [.shortcuts])
        #expect(SettingsSearch("split rename").results(shortcuts: actions).isEmpty)
        #expect(!SettingsSearch("shortcuts").filtersShortcuts)
        #expect(SettingsSearch("close split").filtersShortcuts)
    }
}
