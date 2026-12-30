@testable import FlockKit
import Foundation
import Testing

struct LoadedSettingsTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "loaded-settings-\(UUID().uuidString)")

    private func write(_ text: String, to path: String) throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func projectAndManagedFilesTakePrecedence() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let user = try write(#"""
        {"model":"opus","fastMode":true,"alwaysThinkingEnabled":true,"autoCompactWindow":200000,
         "enabledPlugins":{"a@m":true,"b@m":true,"c@m":false}}
        """#, to: "user.json")
        _ = try write(#"{"autoCompactWindow":300000,"enabledPlugins":{"b@m":false}}"#, to: "app/.claude/settings.json")
        _ = try write(#"{"modelSettings":{"m.1":{"autoCompactWindow":"auto"}}}"#, to: "app/.claude/settings.local.json")
        let managed = try write(#"{"alwaysThinkingEnabled":false}"#, to: "managed.json")
        let app = root.appending(path: "app").path
        #expect(LoadedSettings.current(.claude, directory: app, user: user, managed: managed) == [
            "alwaysThinkingEnabled": "false", "autoCompactWindow": "300000",
            "modelSettings.m.1.autoCompactWindow": #""auto""#, "enabledPlugins.a@m": "true",
        ])
        #expect(LoadedSettings.current(.antigravity, directory: app, user: user, managed: managed) == nil)
        try Data("{".utf8).write(to: user)
        #expect(LoadedSettings.current(.claude, directory: app, user: user, managed: managed) == nil)
    }

    @Test func codexTakesTheThresholdOfTheClosestFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let user = try write("model = \"m\"\nmodel_auto_compact_token_limit = 100\n", to: "config.toml")
        let nested = root.appending(path: "repo/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "repo/.git"), withIntermediateDirectories: true)
        func threshold() -> String? {
            LoadedSettings.current(.codex, directory: nested.path, user: user, managed: user)?["model_auto_compact_token_limit"]
        }
        #expect(LoadedSettings.current(.codex, directory: nested.path, user: user, managed: user)
            == ["model_auto_compact_token_limit": "100"])
        _ = try write("model_auto_compact_token_limit = 200\n", to: "repo/.codex/config.toml")
        #expect(threshold() == "200")
        _ = try write("model_auto_compact_token_limit = 300\n", to: "repo/nested/.codex/config.toml")
        #expect(threshold() == "300")
    }

    @Test func onlyConnectedSessionsWithOtherValuesAreOutdated() throws {
        func session(_ id: String, status: String = "idle", loaded: [String: String]?) -> Catalog.Session {
            var session = Catalog.Session(id: "Flock/\(id)", name: id, directory: "/work", provider: "claude",
                                          terminalID: "", status: status)
            session.loadedSettings = loaded
            return session
        }
        var catalog = Catalog()
        catalog.workspaces = [.init(id: "Flock/w", name: "w", sessions: [
            session("same", loaded: ["window": "2"]), session("old", loaded: ["window": "1"]),
            session("working", status: "working", loaded: [:]), session("unknown", loaded: nil),
            session("gone", status: "disconnected", loaded: [:]),
        ])]
        #expect(LoadedSettings.outdated(in: catalog) { _, _ in ["window": "2"] } == ["Flock/old", "Flock/working"])
        #expect(LoadedSettings.outdated(in: catalog) { _, _ in nil }.isEmpty)
    }
}
