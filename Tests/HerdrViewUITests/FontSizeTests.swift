@testable import HerdrViewUI
import Testing
import ThemeKit

@MainActor struct FontSizeTests {
    @Test func repeatedChangesAddUpAndAreSaved() async throws {
        let model = WindowModel.restoredForTests()
        let services = model.services
        let start = services.storedTheme
        services.start()
        model.perform(.resizeFonts(by: 1))
        model.perform(.resizeFonts(by: 1))
        model.perform(.resizeFonts(by: 1))
        model.perform(.resizeFonts(by: -1))
        #expect(services.theme.bodyFont.size == start.bodyFont.size + 2)
        #expect(services.theme.codeFont.size == start.codeFont.size + 2)
        #expect(services.theme.name == start.name)
        for _ in 0..<500 where services.storedTheme != services.theme || services.storedTheme == start {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.storedTheme.bodyFont.size == start.bodyFont.size + 2)
        model.perform(.resetFontSizes)
        #expect(services.theme == start)
        #expect(!model.isEnabled(.resetFontSizes))
    }

    @Test func sizesAreNoPartOfAPreset() throws {
        let larger = try #require(Theme.vesper.resizingFonts(by: 3))
        #expect(larger.renamedIfCustomized(from: Theme.presets).name == "Vesper")
        #expect(Theme.paper.withPreferences(of: larger).bodyFont == FontSpec(family: "New York", size: 17))
    }

    @Test func sizesStopTogetherAtTheRange() {
        var theme = Theme.system
        theme.bodyFont.size = FontSpec.sizeRange.upperBound
        #expect(theme.resizingFonts(by: 1) == nil)
        #expect(theme.resizingFonts(by: -1)?.codeFont.size == theme.codeFont.size - 1)
        theme.codeFont.size = FontSpec.sizeRange.lowerBound
        #expect(theme.resizingFonts(by: -1) == nil)
    }
}
