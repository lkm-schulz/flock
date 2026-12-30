@testable import HerdrViewUI
import Testing

@MainActor struct RowExpansionTests {
    @Test func rowFollowsItsDefaultUntilToggled() {
        let expansion = RowExpansion()
        #expect(expansion.followsDefault("turn"))
        #expect(!expansion.isExpanded("turn"))
        #expect(expansion.isExpanded("turn", byDefault: true))
        expansion.toggle("turn", byDefault: true)
        #expect(!expansion.isExpanded("turn", byDefault: true))
    }

    /// The running turn expands by default and folds once its reply shows; a row the user collapsed while it ran stays
    /// collapsed, and one the user expanded stays expanded.
    @Test func chosenStateOutlastsAChangeOfTheDefault() {
        let expansion = RowExpansion()
        expansion.toggle("collapsed", byDefault: true)
        expansion.toggle("expanded", byDefault: false)
        #expect(!expansion.followsDefault("collapsed"))
        #expect(!expansion.followsDefault("expanded"))
        #expect(!expansion.isExpanded("collapsed", byDefault: false))
        #expect(!expansion.isExpanded("collapsed", byDefault: true))
        #expect(expansion.isExpanded("expanded", byDefault: true))
        #expect(expansion.isExpanded("expanded", byDefault: false))
    }

    @Test func expandedByDefaultForOffscreenRenders() {
        let expansion = RowExpansion(expandsByDefault: true)
        #expect(!expansion.followsDefault("any"))
        #expect(expansion.isExpanded("any"))
        expansion.toggle("any")
        #expect(!expansion.isExpanded("any"))
    }
}
