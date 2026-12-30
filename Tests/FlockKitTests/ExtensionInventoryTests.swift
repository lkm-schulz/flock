@testable import FlockKit
import Foundation
import Testing

struct ExtensionInventoryTests {
    @Test func preservesPluginScopeAndData() throws {
        let data = Data(#"[{"id":"example@local","scope":"project","enabled":true}]"#.utf8)
        let plugin = try #require(InstalledPlugin.list(data, provider: .claude).first)
        #expect(plugin.enabled == true)
        let arguments = try InstalledPlugin.Action.remove.arguments(provider: .claude, selector: plugin.selector, scope: plugin.scope)
        #expect(arguments == ["plugin", "uninstall", "example@local", "--scope", "project", "--keep-data"])
    }

    @Test func excludesAvailablePlugins() throws {
        let data = Data(#"{"installed":[{"name":"tool","marketplaceName":"demo"}],"available":[{"name":"other"}]}"#.utf8)
        let plugins = try InstalledPlugin.list(data, provider: .codex)
        #expect(plugins.map(\.selector) == ["tool@demo"])
    }

    @Test func rejectsFlagsAndUnsupportedActions() {
        for name in ["--all", "../path", "a@b@c", "name --scope project"] {
            #expect(throws: RuntimeError.self) {
                try InstalledPlugin.Action.install.arguments(provider: .claude, selector: name, scope: "user")
            }
        }
        #expect(throws: RuntimeError.self) {
            try InstalledPlugin.Action.disable.arguments(provider: .codex, selector: "a@b", scope: nil)
        }
    }

    @Test func listsOnlyHookNamesAndSkillDirectoriesWithDefinitions() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let skill = root.appending(path: "skills/example")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: skill.appending(path: "SKILL.md"))
        try Data().write(to: root.appending(path: "skills/other"))
        try Data(#"{"hooks":{"Stop":[]},"model":"sample"}"#.utf8).write(to: root.appending(path: "settings.json"))
        let files = ExtensionSource.sources(.claude, root: root, scope: "Project")
        #expect(files.map(\.names) == [["example"], ["Stop"]])
    }
}
