import FlockKit
import Foundation
import Testing

struct ConfigurationTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var url: URL { directory.appending(path: "configuration") }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func nestedProjectIncludesRootAndStopsThere() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("file")
        try Data().write(to: directory.appending(path: ".git"))
        let nested = directory.appending(path: "src")
        let paths = Provider.projectDirectories(from: nested).map(\.path)
        #expect(paths == [nested.path, directory.path])
    }

    @Test func tomlKeepsCommentsAndIgnoresOtherTablesAndMultilineStrings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = """
        note = '''
        model = "example"
        '''
        model = 'old' # user model
        [profiles.other]
        model = "other"
        """
        try write(source)
        let model = try #require(ConfigurationField.fields(.codex, permissions: false).first)
        try model.save("new", replacing: "old", provider: .codex, to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text == source.replacingOccurrences(of: "'old'", with: #""new""#))
        try model.save(nil, replacing: "new", provider: .codex, to: url)
        #expect(try model.read(from: Data(contentsOf: url), provider: .codex) == nil)
        try model.save("added", replacing: nil, provider: .codex, to: url)
        #expect(try model.read(from: Data(contentsOf: url), provider: .codex) == "added")
    }

    @Test func explicitAntigravityReviewDiffersFromInheritedMode() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let mode = try #require(ConfigurationField.fields(.antigravity, permissions: true).first)
        try mode.save("", replacing: nil, provider: .antigravity, to: url)
        #expect(try mode.read(from: Data(contentsOf: url), provider: .antigravity) == "")
        try mode.save(nil, replacing: "", provider: .antigravity, to: url)
        #expect(try mode.read(from: Data(contentsOf: url), provider: .antigravity) == nil)
    }

    @Test func nestedPermissionsKeepRulesAndNumericLiterals() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = #"{"permissions":{"allow":["Read"],"extra":1.00},"other":3}"#
        try write(source)
        let field = try #require(ConfigurationField.fields(.claude, permissions: true).first)
        try field.save("plan", replacing: nil, provider: .claude, to: url)
        #expect(try field.read(from: Data(contentsOf: url), provider: .claude) == "plan")
        try field.save(nil, replacing: "plan", provider: .claude, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == source)
    }

    @Test(arguments: [#"{"model":"a","other":true}"#, #"{"model":"a"}"#])
    func resetUserOverride(_ text: String) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write(text)
        let model = try #require(ConfigurationField.fields(.antigravity, permissions: false).first)
        try model.save(nil, replacing: "a", provider: .antigravity, to: url)
        #expect(try model.read(from: Data(contentsOf: url), provider: .antigravity) == nil)
    }

    @Test(arguments: [#"{"model":"changed"}"#, #"{"model":{}}"#, "[bad]"])
    func refuseStaleOrMalformedInput(_ text: String) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write(text)
        let model = try #require(ConfigurationField.fields(.claude, permissions: false).first)
        #expect(throws: (any Error).self) {
            try model.save("new", replacing: "old", provider: .claude, to: url)
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == text)
    }
}
