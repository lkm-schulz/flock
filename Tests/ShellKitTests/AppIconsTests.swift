import Foundation
import ShellKit
import Testing

struct AppIconCatalogTests {
    private let catalog = AppIconCatalog(default: "a", icons: [AppIconInfo(id: "a", name: "A"), AppIconInfo(id: "b", name: "B")])

    @Test func parsesIconsJSON() throws {
        let json = #"{"default":"a","icons":[{"id":"a","name":"A"},{"id":"b","name":"B"}]}"#
        #expect(AppIconCatalog(json: Data(json.utf8)) == catalog)
        #expect(AppIconCatalog(json: Data(#"{"default":"a","icons":[]}"#.utf8)) == nil)
        #expect(AppIconCatalog(json: Data("nope".utf8)) == nil)
    }

    @Test func installedIconFallsBackToDefault() {
        #expect(catalog.installedID(infoValue: "b") == "b")
        #expect(catalog.installedID(infoValue: nil) == "a")
        #expect(catalog.installedID(infoValue: "gone") == "a")
    }

    @Test func overrideOnlyForKnownOtherIcon() {
        #expect(catalog.override(stored: "b", installed: "a") == "b")
        #expect(catalog.override(stored: "a", installed: "a") == nil)
        #expect(catalog.override(stored: "", installed: "a") == nil)
        #expect(catalog.override(stored: "gone", installed: "a") == nil)
    }
}
