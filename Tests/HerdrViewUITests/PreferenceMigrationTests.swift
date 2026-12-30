import Foundation
@testable import HerdrViewUI
import Testing

struct SidebarSwitchTests {
    @Test func parsesTheEntireDurationWithEitherDecimalSeparator() {
        for text in ["0.75", "0,75", ".75", " 0.75 "] {
            #expect(SidebarSwitch.parse(text) == 0.75)
        }
        #expect(SidebarSwitch.parse("0.3") == 0.3)
        #expect(SidebarSwitch.parse("1.2") == 1.2)
        for text in ["", "0", "-0.1", "10.1", "0.75.2", "1,2.3", "2 s", "NaN", "1e1"] {
            #expect(SidebarSwitch.parse(text) == nil)
        }
    }

    @Test func fractionalSecondsSurviveDisablingAndReenabling() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for seconds in [0.3, 0.75, 1.2, 1.5, 10] {
            defaults.set(seconds, forKey: PreferenceKey.sidebarSwitchDuration)
            defaults.set(false, forKey: PreferenceKey.expandSidebarOnSwitch)
            #expect(SidebarSwitch.duration(in: defaults) == 0)
            defaults.set(true, forKey: PreferenceKey.expandSidebarOnSwitch)
            #expect(SidebarSwitch.duration(in: defaults) == seconds)
        }
        for invalid in [-1.0, 0, 10.1] {
            defaults.set(invalid, forKey: PreferenceKey.sidebarSwitchDuration)
            #expect(SidebarSwitch.duration(in: defaults) == SidebarSwitch.standard)
        }
    }
}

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
        for name in ["theme.json", "statusline.json", "chat-keys.json", "drafts.json", "config.toml"] {
            try Data(name.utf8).write(to: source.appending(path: name))
        }
        let theme = destination.appending(path: "theme.json")
        try Data("custom".utf8).write(to: theme)
        func migrate() throws {
            try PreferenceMigration.importHerdrView(into: destination, from: source, defaults: defaults, domain: domain)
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
        #expect(!manager.fileExists(atPath: destination.appending(path: "config.toml").path))

        defaults.removeObject(forKey: "workingDays")
        try manager.removeItem(at: theme)
        try migrate()
        #expect(defaults.object(forKey: "workingDays") == nil)
        #expect(!manager.fileExists(atPath: theme.path))
    }
}
