import Foundation
@testable import HerdrViewUI
import Testing

struct PreferenceMigrationTests {
    @Test func importsOnlySharedPreferencesOnceAndKeepsFlockChanges() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let source = root.appending(path: "HerdrView")
        let destination = root.appending(path: "Flock")
        let domain = "test.\(UUID().uuidString)"
        let suite = "test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: domain)
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        defaults.setPersistentDomain([
            "expandRunningTurn": true, "workingDays": 63, "alertSound": false, "chatBubbles": false,
            "appIcon": "legacy", "settingsTab": "integrations", "focusPaneInHerdr": false, "reuseHerdrClient": true,
        ], forName: domain)
        defaults.set(true, forKey: "chatBubbles")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let config = root.appending(path: "config.toml")
        let original = root.appending(path: "dotfile")
        try Data("[keys]".utf8).write(to: original)
        try manager.createSymbolicLink(at: config, withDestinationURL: original)
        for name in ["theme.json", "statusline.json", "chat-keys.json", "drafts.json"] {
            try Data(name.utf8).write(to: source.appending(path: name))
        }
        let theme = destination.appending(path: "theme.json")
        try Data("custom".utf8).write(to: theme)
        func migrate() throws {
            try PreferenceMigration.importHerdrView(into: destination, from: source, config: config, defaults: defaults, domain: domain)
        }

        try migrate()
        #expect(defaults.bool(forKey: "expandRunningTurn"))
        #expect(defaults.integer(forKey: "workingDays") == 63)
        #expect(defaults.object(forKey: "alertSound") as? Bool == false)
        #expect(defaults.bool(forKey: "chatBubbles"))
        #expect(defaults.object(forKey: PreferenceKey.markSeenInHerdr) as? Bool == false)
        for key in ["appIcon", "settingsTab", "reuseHerdrClient"] {
            #expect(defaults.object(forKey: key) == nil)
        }
        #expect(try String(contentsOf: theme, encoding: .utf8) == "custom")
        #expect(!manager.fileExists(atPath: destination.appending(path: "drafts.json").path))
        for name in ["statusline.json", "chat-keys.json"] {
            #expect(try Data(contentsOf: destination.appending(path: name)) == Data(name.utf8))
        }
        let imported = destination.appending(path: "config.toml")
        #expect(try Data(contentsOf: imported) == Data("[keys]".utf8))
        try Data("new".utf8).write(to: imported)
        #expect(try Data(contentsOf: original) == Data("[keys]".utf8))

        defaults.removeObject(forKey: "workingDays")
        try manager.removeItem(at: theme)
        try migrate()
        #expect(defaults.object(forKey: "workingDays") == nil)
        #expect(!manager.fileExists(atPath: theme.path))
    }
}
