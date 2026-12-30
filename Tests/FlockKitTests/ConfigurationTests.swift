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

    @Test func claudeWindowStoresTokensAndResetsToAuto() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let field = try #require(ConfigurationField.fields(.claude, permissions: false).first {
            $0.key == "autoCompactWindow"
        })
        let source = #"{"env":{"CLAUDE_AUTOCOMPACT_PCT_OVERRIDE":"80"},"model":"test"}"#
        try write(source)
        try field.save("300000", replacing: nil, provider: .claude, to: url)
        let data = try Data(contentsOf: url)
        let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(settings?["autoCompactWindow"] as? Int == 300_000)
        #expect(try field.read(from: data, provider: .claude) == "300000")
        for invalid in ["80", "300k", "1100000"] {
            #expect(throws: (any Error).self) {
                try field.save(invalid, replacing: "300000", provider: .claude, to: url)
            }
        }
        try field.save("1000000", replacing: "300000", provider: .claude, to: url)
        try field.save(nil, replacing: "1000000", provider: .claude, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == source)
    }

    @Test func claudeWindowReadsCustomTokenCounts() throws {
        let field = try #require(ConfigurationField.fields(.claude, permissions: false).first {
            $0.key == "autoCompactWindow"
        })
        let custom = Data(#"{"autoCompactWindow":150000}"#.utf8)
        #expect(try field.read(from: custom, provider: .claude) == "150000")
        let invalid = Data(#"{"autoCompactWindow":99999}"#.utf8)
        #expect(throws: (any Error).self) {
            try field.read(from: invalid, provider: .claude)
        }
    }

    @Test func claudeModelWindowInheritsWithoutChangingOtherSettings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = """
        {"autoCompactWindow":300000,"modelSettings":{
          "claude-opus-5-6":{"autoCompactWindow":400000},
          "custom.v2":{"maxEffortLevel":"high"}
        }}
        """
        try write(source)
        let data = Data(source.utf8)
        let fields = try ConfigurationField.modelWindows(from: data)
        let opus = try #require(fields.first { $0.windowModelID == "claude-opus-5-6" })
        let custom = try #require(fields.first { $0.windowModelID == "custom.v2" })
        #expect(try opus.read(from: data, provider: .claude) == "400000")
        #expect(try custom.read(from: data, provider: .claude) == nil)
        try custom.save("auto", replacing: nil, provider: .claude, to: url)
        #expect(try custom.read(from: Data(contentsOf: url), provider: .claude) == "auto")
        try custom.save("200000", replacing: "auto", provider: .claude, to: url)
        #expect(throws: (any Error).self) {
            try custom.save(nil, replacing: "auto", provider: .claude, to: url)
        }
        try custom.save(nil, replacing: "200000", provider: .claude, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == source)
        try opus.save(nil, replacing: "400000", provider: .claude, to: url)
        #expect(try opus.read(from: Data(contentsOf: url), provider: .claude) == nil)
    }

    @Test func codexThresholdEditsOnlyRootInteger() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "model_auto_compact_token_limit"
        let field = try #require(ConfigurationField.fields(.codex, permissions: false).first { $0.key == key })
        let source = """
        note = '''
        \(key) = 123
        '''
        \(key) = 150_000 # limit
        [profiles.other]
        \(key) = 321
        """
        try write(source)
        let stored = try field.save("0200000", replacing: "150000", provider: .codex, to: url)
        #expect(stored == "200000")
        #expect(try String(contentsOf: url, encoding: .utf8) == source.replacingOccurrences(of: "150_000", with: "200000"))
        for invalid in ["0", "-1", "2.5", "1000\nother = 1"] {
            #expect(throws: (any Error).self) {
                try field.save(invalid, replacing: stored, provider: .codex, to: url)
            }
        }
        try field.save(nil, replacing: stored, provider: .codex, to: url)
        #expect(try field.read(from: Data(contentsOf: url), provider: .codex) == nil)
        try field.save("123456", replacing: nil, provider: .codex, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8).hasPrefix("\(key) = 123456\n"))
    }

    @Test(arguments: [#""model_auto_compact_token_limit" = 150_000"#, "'model_auto_compact_token_limit' = 0x249F0"])
    func resetCodexThresholdWithAlternateSpelling(_ assignment: String) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let field = try #require(ConfigurationField.fields(.codex, permissions: false).first {
            $0.key == "model_auto_compact_token_limit"
        })
        try write(assignment + " # limit")
        try field.save(nil, replacing: "150000", provider: .codex, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "# limit")
    }

    @Test func rejectQuotedCodexTokenCount() throws {
        let field = try #require(ConfigurationField.fields(.codex, permissions: false).first {
            $0.key == "model_auto_compact_token_limit"
        })
        let data = Data(#"model_auto_compact_token_limit = "150000""#.utf8)
        #expect(throws: (any Error).self) { try field.read(from: data, provider: .codex) }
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
