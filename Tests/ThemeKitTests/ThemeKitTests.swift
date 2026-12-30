import Foundation
import Testing
import TestSupport
import ThemeKit

@Suite struct ThemeTests {
    @Test func decodesFilesWithoutNewFields() throws {
        let legacy = """
        {"name":"Old","light":{"background":{"red":1,"green":1,"blue":1,"alpha":1},
        "foreground":{"red":0,"green":0,"blue":0,"alpha":1},"accent":{"red":1,"green":0,"blue":0,"alpha":1}},
        "dark":{"background":{"red":0,"green":0,"blue":0,"alpha":1},
        "foreground":{"red":1,"green":1,"blue":1,"alpha":1},"accent":{"red":1,"green":0,"blue":0,"alpha":1}},
        "bodyFont":{"size":14},"codeFont":{"size":13},"lineSpacing":3}
        """
        let theme = try JSONDecoder().decode(Theme.self, from: Data(legacy.utf8))
        #expect(theme.name == "Old")
        #expect(theme.appearance == .system)
        #expect(!theme.usesSystemColors)
        #expect(theme.backgroundOpacity == 1)
        #expect(theme.backgroundBlur)
        #expect(!theme.isTranslucent)
        #expect(theme.inlineCode == .orange)
        #expect(!theme.colorInlineCode)
    }

    /// A theme file with `fields` after the required ones.
    private func themeJSON(name: String, _ fields: String = "") -> Data {
        let palette = #"{"background":{"red":1,"green":1,"blue":1,"alpha":1},"#
            + #""foreground":{"red":0,"green":0,"blue":0,"alpha":1},"accent":{"red":1,"green":0,"blue":0,"alpha":1}}"#
        return Data((#"{"name":"\#(name)","light":\#(palette),"dark":\#(palette),"#
            + #""bodyFont":{"size":14},"codeFont":{"size":13},"lineSpacing":3\#(fields)}"#).utf8)
    }

    @Test func inlineCodeColorWithoutFieldComesFromPresetOfSameName() throws {
        let vesper = try JSONDecoder().decode(Theme.self, from: themeJSON(name: "Vesper"))
        #expect(vesper.inlineCode == Theme.vesper.inlineCode)
        #expect(!vesper.colorInlineCode)
        #expect(try JSONDecoder().decode(Theme.self, from: themeJSON(name: "Custom")).inlineCode == .orange)
    }

    /// Files from before `colorInlineCode` held `inlineCode` only while inline code was colored.
    @Test func savedInlineCodeColorWithoutToggleTurnsColoringOn() throws {
        let saved = #","inlineCode":{"light":{"red":0,"green":0,"blue":1,"alpha":1},"dark":{"red":0,"green":1,"blue":0,"alpha":1}}"#
        let theme = try JSONDecoder().decode(Theme.self, from: themeJSON(name: "Custom", saved))
        #expect(theme.colorInlineCode)
        #expect(theme.inlineCode == AdaptiveColor(light: 0x0000FF, dark: 0x00FF00))
        let off = try JSONDecoder().decode(Theme.self, from: themeJSON(name: "Custom", saved + #","colorInlineCode":false"#))
        #expect(!off.colorInlineCode)
    }

    @Test func inlineCodeSettingsRoundTrip() throws {
        var theme = Theme.paper
        theme.colorInlineCode = true
        theme.inlineCode.dark = RGBAColor(hex: 0x123456)
        #expect(try JSONDecoder().decode(Theme.self, from: JSONEncoder().encode(theme)) == theme)
        theme.colorInlineCode = false
        #expect(try JSONDecoder().decode(Theme.self, from: JSONEncoder().encode(theme)) == theme)
    }

    @Test func coloringInlineCodeKeepsPresetButChangingItsColorDoesNot() {
        var theme = Theme.fjord
        theme.colorInlineCode = true
        #expect(theme.withPreferences(of: .fjord) == .fjord)
        #expect(Theme.sage.withPreferences(of: theme).colorInlineCode)
        theme.inlineCode.light = RGBAColor(hex: 0x000000)
        #expect(theme.withPreferences(of: .fjord) != .fjord)
    }

    /// WCAG 2 contrast ratio.
    private func contrast(_ a: RGBAColor, _ b: RGBAColor) -> Double {
        func luminance(_ c: RGBAColor) -> Double {
            func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel(c.red) + 0.7152 * channel(c.green) + 0.0722 * channel(c.blue)
        }
        let (high, low) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
        return (high + 0.05) / (low + 0.05)
    }

    @Test func presetInlineCodeColorsAreReadable() {
        for preset in Theme.presets {
            for dark in [false, true] {
                let ratio = contrast(preset.inlineCode.color(dark: dark), preset.palette(dark: dark).background)
                #expect(ratio >= 4.5, "\(preset.name) \(dark ? "dark" : "light"): \(ratio)")
            }
        }
        #expect(Set(Theme.presets.map(\.inlineCode)).count == Theme.presets.count)
        #expect(Theme.presets.allSatisfy { !$0.colorInlineCode })
    }

    @Test func backgroundOpacityStaysInRange() throws {
        var theme = Theme.default
        theme.backgroundOpacity = 0.2
        #expect(theme.backgroundOpacity == 0.5)
        theme.backgroundOpacity = 1.4
        #expect(theme.backgroundOpacity == 1)
        theme.backgroundOpacity = 0.85
        #expect(theme.isTranslucent)
        let stored = #"{"name":"T","light":{"background":{"red":1,"green":1,"blue":1,"alpha":1},"#
            + #""foreground":{"red":0,"green":0,"blue":0,"alpha":1},"accent":{"red":1,"green":0,"blue":0,"alpha":1}},"#
            + #""dark":{"background":{"red":0,"green":0,"blue":0,"alpha":1},"#
            + #""foreground":{"red":1,"green":1,"blue":1,"alpha":1},"accent":{"red":1,"green":0,"blue":0,"alpha":1}},"#
            + #""bodyFont":{"size":14},"codeFont":{"size":13},"lineSpacing":3,"backgroundOpacity":0.1,"backgroundBlur":false}"#
        let decoded = try JSONDecoder().decode(Theme.self, from: Data(stored.utf8))
        #expect(decoded.backgroundOpacity == 0.5)
        #expect(!decoded.backgroundBlur)
        #expect(try JSONDecoder().decode(Theme.self, from: JSONEncoder().encode(theme)) == theme)
    }

    @Test func presetKeepsPreferences() {
        var current = Theme.vesper
        current.appearance = .dark
        current.backgroundOpacity = 0.9
        current.backgroundBlur = false
        let chosen = Theme.fjord.withPreferences(of: current)
        #expect(chosen.appearance == .dark && chosen.backgroundOpacity == 0.9 && !chosen.backgroundBlur)
        #expect(chosen.light == Theme.fjord.light && chosen.bodyFont == Theme.fjord.bodyFont)
        #expect(current.withPreferences(of: .vesper) == .vesper)
    }

    @Test func presets() throws {
        #expect(Set(Theme.presets.map(\.name)).count == Theme.presets.count)
        #expect(Theme.presets.first == .system)
        #expect(Theme.system.usesSystemColors)
        #expect(Theme.vesper.dark.background == RGBAColor(hex: 0x101010))
        #expect(Theme.vesper.palette(dark: false) == Theme.vesper.light)
        for preset in Theme.presets {
            let data = try JSONEncoder().encode(preset)
            #expect(try JSONDecoder().decode(Theme.self, from: data) == preset)
        }
    }

    @Test func fileStoreUsesConfiguredThemeOnlyWhenNoThemeIsSaved() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "theme.json")
        let store = FileThemeStore(url: url, defaultTheme: .flock)
        var themes = store.themes().makeAsyncIterator()
        #expect(await themes.next() == .flock)
        try await store.save(.system)
        let reopened = FileThemeStore(url: url, defaultTheme: .flock)
        var saved = reopened.themes().makeAsyncIterator()
        #expect(await saved.next() == .system)
    }

    @Test func inMemoryStoreReportsFailureKeepingTheme() async throws {
        let store = InMemoryThemeStore(theme: .fjord)
        var states = store.states().makeAsyncIterator()
        #expect(await states.next() == ThemeState(theme: .fjord))
        let error = ThemeError.unreadable(path: "/t", reason: "bad", backupPath: "/t.bak")
        store.fail(error)
        #expect(await states.next() == ThemeState(theme: .fjord, error: error))
    }

    @Test func inMemoryStoreNotifies() async throws {
        let store = InMemoryThemeStore()
        var iterator = store.themes().makeAsyncIterator()
        #expect(await iterator.next() == .default)
        var dark = Theme.default
        dark.lineSpacing = 6
        try await store.save(dark)
        #expect(await iterator.next() == dark)
    }
}
