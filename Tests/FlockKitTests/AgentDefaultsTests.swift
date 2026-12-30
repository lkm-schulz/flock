@testable import FlockKit
import Foundation
import Testing

struct AgentDefaultsTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "agent-defaults-\(UUID().uuidString)")

    private func write(_ text: String, to path: String) throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func separatesUserProjectAndManagedValues() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let user = try write(#"{"model":"opus","fastMode":"maybe","modelSettings":{"m1":{"autoCompactWindow":200000}}}"#, to: ".claude/settings.json")
        let managed = try write(#"{"permissions":{"defaultMode":"plan"}}"#, to: "managed.json")
        let project = try write(#"{"model":"haiku","modelSettings":{"m2":{"autoCompactWindow":"auto"}}}"#, to: "app/.claude/settings.json")
        let local = try write(#"{"model":7}"#, to: "app/.claude/settings.local.json")
        let app = root.appending(path: "app").path

        // The home directory as a project reads the user file, which is no override.
        let defaults = AgentDefaults.load(.claude, directories: [app, app, root.path], user: user, managed: managed)
        #expect(defaults.problem == nil)
        #expect(defaults.values["model"]?.stored == "opus")
        #expect(defaults.values["effortLevel"] == .init())
        #expect(defaults.values["fastMode"]?.problem != nil)
        #expect(defaults.managed.mapValues(\.stored) == ["permissions.defaultMode": "plan"])
        #expect(defaults.windows.map(\.windowModelID) == ["m1"])
        #expect(defaults.values[try #require(defaults.windows.first).key]?.stored == "200000")
        let overrides = defaults.overrides.filter { $0.field.key == "model" }
        #expect(overrides.map(\.file.path) == [project.path, local.path])
        #expect(overrides.map(\.project.lastPathComponent) == ["app", "app"])
        #expect(overrides[0].value.stored == "haiku")
        #expect(overrides[1].value.problem != nil)
        #expect(defaults.overrides.compactMap(\.field.windowModelID) == ["m2"])
        #expect(defaults.overrides.count == 3)
    }

    @Test func missingUserFileHasUnsetValues() {
        let missing = root.appending(path: "none.toml")
        let defaults = AgentDefaults.load(.codex, directories: [], user: missing, managed: missing)
        #expect(defaults.problem == nil)
        #expect(defaults.values.count == ConfigurationField.all(.codex).count)
        #expect(defaults.values.values.allSatisfy { $0 == .init() })
    }
}
