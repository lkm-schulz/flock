@testable import HerdrViewUI
import ShellKit
import Testing

struct SettingsSearchTests {
    @Test func matchesWordsWithinOneSection() {
        let query = SettingsSearch("  BLUR  background ")
        #expect(query.results().map(\.id) == [.appearance])
        #expect(query.includes(.background))
        #expect(!query.includes(.colors))
        #expect(SettingsSearch("blur spelling").results().isEmpty)
        #expect(SettingsSearch("   ").results().count == SettingsSearch.pages.count)
    }

    @Test func searchesInjectedSettingsAndWidgetNames() {
        #expect(SettingsSearch("confirm archive").results().map(\.id) == [.general])
        #expect(SettingsSearch("working hours").results().map(\.id) == [.general])
        #expect(SettingsSearch("mcp").results(agents: "MCP Servers").map(\.id) == [.agents])
        #expect(SettingsSearch("git branch").results().map(\.id) == [.statusline])
    }

    @Test func shortcutsSearchMatchesOneActionAtATime() {
        let actions = ["Windows Close Split", "Sessions Rename Session"]
        #expect(SettingsSearch("split close").results(shortcuts: actions).map(\.id) == [.shortcuts])
        #expect(SettingsSearch("split rename").results(shortcuts: actions).isEmpty)
        #expect(!SettingsSearch("shortcuts").filtersShortcuts)
        #expect(SettingsSearch("close split").filtersShortcuts)
    }
}
