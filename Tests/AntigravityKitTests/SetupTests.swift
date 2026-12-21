@testable import AntigravityKit
import AgentKit
import Foundation
import HerdrKit
import Testing

@Suite struct SetupTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "agy-setup-\(UUID().uuidString)")
    var home: GeminiHome { GeminiHome(url: root.appending(path: ".gemini")) }

    static let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let scripts = [
        AntigravitySetup.hookScriptName: repo.appending(path: "hooks/\(AntigravitySetup.hookScriptName)"),
        AntigravitySetup.statuslineScriptName: repo.appending(path: "hooks/\(AntigravitySetup.statuslineScriptName)"),
    ]

    @Test func hookEntryKeepsOtherEntries() throws {
        let existing: JSONValue = ["herdr": ["PreInvocation": [["type": "command", "command": "x"]]], "mine": [:]]
        let merged = try AntigravitySetup.hooks(existing, home: home)
        #expect(merged["herdr"] == existing["herdr"])
        #expect(merged["mine"] == [:])
        let hook = merged["herdr-view"]?["PreToolUse"]?.arrayValue?.first?["hooks"]?.arrayValue?.first
        #expect(hook?["command"]?.stringValue == "python3 -I '\(home.hookScript.path)'")
        #expect(hook?["timeout"] == 330)
        #expect(AntigravitySetup.hooksInstalled(merged, home: home))
        #expect(!AntigravitySetup.hooksInstalled(existing, home: home))
    }

    @Test func statusLineWrapsExistingCommandOnce() throws {
        let prefix = AntigravitySetup.statuslinePrefix(home)
        let settings: JSONValue = ["statusLine": ["type": "command", "command": "echo 'hi'", "padding": 1], "x": true]
        let wrapped = try AntigravitySetup.statusLine(settings, home: home)
        #expect(wrapped["statusLine"]?["command"]?.stringValue == "\(prefix) 'echo '\\''hi'\\'''")
        #expect(wrapped["statusLine"]?["padding"] == 1)
        #expect(wrapped["x"] == true)
        #expect(try AntigravitySetup.statusLine(wrapped, home: home) == wrapped)
        #expect(AntigravitySetup.statusLineProblem(wrapped, home: home) == nil)
    }

    @Test func statusLineWithoutCommandStacksBelowDefault() throws {
        let settings = try AntigravitySetup.statusLine(["trustedWorkspaces": []], home: home)
        #expect(settings["statusLine"]?["command"]?.stringValue == AntigravitySetup.statuslinePrefix(home))
        #expect(settings["statusLine"]?["stack_with_default"] == true)
        #expect(settings["trustedWorkspaces"] == [])
    }

    @Test func statusLineRejectsForeignWrapperAndReportsDisabled() throws {
        #expect(throws: AntigravitySetupError.self) {
            try AntigravitySetup.statusLine(["statusLine": ["command": "/elsewhere/herdr-view-statusline.sh"]], home: home)
        }
        var disabled = try AntigravitySetup.statusLine(nil, home: home)
        if case var .object(line)? = disabled["statusLine"], case var .object(object) = disabled {
            line["enabled"] = false
            object["statusLine"] = .object(line)
            disabled = .object(object)
        }
        #expect(AntigravitySetup.statusLineProblem(disabled, home: home)?.contains("disabled") == true)
    }

    @Test func installCopiesScriptsMergesAndBacksUpOnce() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        let original = Data(#"{"mine": {"Stop": [{"command": "true"}]}}"#.utf8)
        try original.write(to: home.hooksFile)

        #expect(try AntigravitySetup.install(home: home, scripts: Self.scripts))
        #expect(fm.isExecutableFile(atPath: home.hookScript.path))
        #expect(fm.isExecutableFile(atPath: home.statuslineScript.path))
        let hooks = try #require(try AntigravitySetup.read(home.hooksFile))
        #expect(hooks["mine"] != nil)
        #expect(AntigravitySetup.hooksInstalled(hooks, home: home))
        let backup = home.hooksFile.deletingLastPathComponent().appending(path: "hooks.json.herdr-view.bak")
        #expect(try Data(contentsOf: backup) == original)
        #expect(AntigravitySetup.statusLineProblem(try AntigravitySetup.read(home.settingsFile), home: home) == nil)
        // No settings file existed, so it has no backup.
        #expect(!fm.fileExists(atPath: home.settingsFile.path + ".herdr-view.bak"))

        #expect(try !AntigravitySetup.install(home: home, scripts: Self.scripts))
        try Data(#"{"other": {}}"#.utf8).write(to: home.hooksFile)
        #expect(try AntigravitySetup.install(home: home, scripts: Self.scripts))
        #expect(try Data(contentsOf: backup) == original)
    }

    @Test func installRefusesInvalidJSON() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: home.hooksFile)
        #expect(throws: AntigravitySetupError.self) { try AntigravitySetup.install(home: home, scripts: Self.scripts) }
        #expect(try Data(contentsOf: home.hooksFile) == Data("{ not json".utf8))
    }

    @Test func installEditsSymlinkTargetAndKeepsMode() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let target = root.appending(path: "dotfiles/hooks.json")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        let original = Data(#"{"mine": {}}"#.utf8)
        try original.write(to: target)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try fm.createSymbolicLink(at: home.hooksFile, withDestinationURL: target)

        #expect(try AntigravitySetup.install(home: home, scripts: Self.scripts))
        #expect(try fm.destinationOfSymbolicLink(atPath: home.hooksFile.path) == target.path)
        let hooks = try #require(try AntigravitySetup.read(target))
        #expect(hooks["mine"] == [:])
        #expect(AntigravitySetup.hooksInstalled(hooks, home: home))
        #expect(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o600)
        let backup = target.path + ".herdr-view.bak"
        #expect(fm.contents(atPath: backup) == original)
        #expect(try fm.attributesOfItem(atPath: backup)[.posixPermissions] as? Int == 0o600)
        #expect(!fm.fileExists(atPath: home.hooksFile.path + ".herdr-view.bak"))
    }

    @Test func installRefusesNonObjectJSON() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[1]".utf8).write(to: home.settingsFile)
        let error = #expect(throws: (any Error).self) { try AntigravitySetup.install(home: home, scripts: Self.scripts) }
        #expect(error?.localizedDescription.contains("not a JSON object") == true)
        #expect(fm.contents(atPath: home.settingsFile.path) == Data("[1]".utf8))
    }

    @Test func unreadableConfigReportsReason() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.hooksFile)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: home.hooksFile.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.hooksFile.path) }
        let error = #expect(throws: (any Error).self) { try AntigravitySetup.read(home.hooksFile) }
        #expect(error?.localizedDescription.contains("ermission") == true)
    }

    @Test func failingStatuslineCaptureShowsInSetup() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.url, withIntermediateDirectories: true)
        _ = try AntigravitySetup.install(home: home, scripts: Self.scripts)
        let bridge = root.appending(path: "app")
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: bridge, input: NoInput(), scripts: Self.scripts,
            herdr: { _ in "antigravity-cli: current (v4) (/x)" }
        )
        let log = bridge.appending(path: "antigravity/logs/statusline.log")
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("2026-12-04T10:00:00+0100 PermissionError: denied\n".utf8).write(to: log)
        let state = await integration.setup().components.first { $0.id == "statusline" }?.state
        guard case let .broken(_, reason)? = state else {
            Issue.record("statusline state \(String(describing: state))")
            return
        }
        #expect(reason.contains("PermissionError: denied"))
    }

    @Test func installKeepsTextOfUntouchedMembers() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        try Data("""
        {
          "z": 1.0,
          "big": 12345678901234567890,
          "statusLine": {"type": "command", "command": "echo hi", "padding": 2.50}
        }

        """.utf8).write(to: home.settingsFile)
        try Data(#"{"zz": {"Stop": [{"command": "true", "timeout": 5.0}]}}"#.utf8).write(to: home.hooksFile)
        #expect(try AntigravitySetup.install(home: home, scripts: Self.scripts))
        let settings = try String(contentsOf: home.settingsFile, encoding: .utf8)
        let command = AntigravitySetup.statuslinePrefix(home) + " 'echo hi'"
        let encoded = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        #expect(settings == """
        {
          "z": 1.0,
          "big": 12345678901234567890,
          "statusLine": {"type": "command", "command": \(encoded), "padding": 2.50}
        }

        """.replacingOccurrences(of: "\\/", with: "/"))
        let hooks = try String(contentsOf: home.hooksFile, encoding: .utf8)
        #expect(hooks.hasPrefix(#"{"zz": {"Stop": [{"command": "true", "timeout": 5.0}]}, "herdr-view": {"#))
    }

    @Test func refusesNonStringStatusLineCommandWithPath() throws {
        let settings: JSONValue = ["statusLine": ["type": "command", "command": ["ccstatusline"]]]
        let error = #expect(throws: AntigravitySetupError.self) { try AntigravitySetup.statusLine(settings, home: home) }
        #expect(error?.localizedDescription.contains(home.settingsFile.path) == true)
    }

    @Test func setupErrorsNameTheFile() {
        let form = #expect(throws: AntigravitySetupError.self) {
            try AntigravitySetup.statusLine(["statusLine": "x"], home: home)
        }
        #expect(form?.localizedDescription.contains(home.settingsFile.path) == true)
        let hooks = #expect(throws: AntigravitySetupError.self) { try AntigravitySetup.hooks([1], home: home) }
        #expect(hooks?.localizedDescription.contains(home.hooksFile.path) == true)
        let settings = #expect(throws: AntigravitySetupError.self) { try AntigravitySetup.statusLine([1], home: home) }
        #expect(settings?.localizedDescription.contains(home.settingsFile.path) == true)
    }

    @Test func restartNoticeSurvivesFailingHerdrInstall() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.url.appending(path: "antigravity-cli"), withIntermediateDirectories: true)
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: root.appending(path: "app"), input: NoInput(), scripts: Self.scripts,
            herdr: { arguments in
                if arguments == ["integration", "status"] { return "antigravity-cli: not installed (/x)" }
                throw AgentError.rejected("herdr failed")
            }
        )
        await #expect(throws: AgentError.self) { _ = try await integration.install() }
        #expect(await integration.setup().notice == AntigravityIntegration.restartNotice)
    }

    @Test func offersInstallOnlyWhenAntigravityIsPresent() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        // A gemini home of Gemini CLI alone: no agy binary, no antigravity-cli directory.
        try fm.createDirectory(at: home.url.appending(path: "tmp"), withIntermediateDirectories: true)
        func integration(agy: String?) -> AntigravityIntegration {
            AntigravityIntegration(
                geminiHome: home.url, bridge: root.appending(path: "app"), input: NoInput(), scripts: Self.scripts,
                herdr: { _ in "antigravity-cli: not installed (/x)" }, agyBinary: { agy }
            )
        }
        #expect(await integration(agy: nil).setup().actions.isEmpty)
        #expect(await integration(agy: "/bin/agy").setup().actions.map(\.id) == ["antigravity-install"])
        try fm.createDirectory(at: home.url.appending(path: "antigravity-cli"), withIntermediateDirectories: true)
        #expect(await integration(agy: nil).setup().actions.map(\.id) == ["antigravity-install"])
    }

    @Test func configProblemReachesLaunchSetup() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: home.settingsFile)
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: root.appending(path: "app"), input: NoInput(), scripts: Self.scripts,
            herdr: { _ in "antigravity-cli: current (v4) (/x)" }, agyBinary: { "/bin/agy" }
        )
        let setup = await integration.setup()
        #expect(setup.problem?.contains(home.settingsFile.path) == true)
        // The launch action runs and fails with the reason, which the app shows under "Antigravity Setup".
        let action = try #require(setup.actions.first { $0.runsAtLaunch })
        let error = await #expect(throws: (any Error).self) { _ = try await action.perform() }
        #expect(error?.localizedDescription.contains(home.settingsFile.path) == true)
    }

    @Test func hookFailureShowsInSetupAndProblems() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home.url, withIntermediateDirectories: true)
        _ = try AntigravitySetup.install(home: home, scripts: Self.scripts)
        let bridge = root.appending(path: "app")
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: bridge, input: NoInput(), scripts: Self.scripts,
            herdr: { _ in "antigravity-cli: current (v4) (/x)" }
        )
        let log = bridge.appending(path: "antigravity/logs/hook.log")
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("2026-12-04T10:00:00+0100 info HerdrView is not running\n2026-12-04T10:00:01+0100 failure Cannot read /x/settings.json: bad\n".utf8)
            .write(to: log)
        let state = await integration.setup().components.first { $0.id == "hook" }?.state
        guard case let .broken(_, reason)? = state else {
            Issue.record("hook state \(String(describing: state))")
            return
        }
        #expect(reason.contains("Cannot read /x/settings.json: bad"))
        var problems = integration.problems().makeAsyncIterator()
        let problem = await problems.next() ?? nil
        #expect(problem == "Approvals go to the terminal: Cannot read /x/settings.json: bad")
        try Data("2026-12-04T10:00:02+0100 ok Approvals reach HerdrView again.\n".utf8).write(to: log)
        #expect(await problems.next() == .some(nil))
    }

    @Test func failedReleaseShowsInProblems() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let bridge = root.appending(path: "app")
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: bridge, input: NoInput(), scripts: [:], herdr: { _ in "" }
        )
        let requests = bridge.appending(path: "antigravity/requests")
        try fm.createDirectory(at: requests, withIntermediateDirectories: true)
        // A file where the responses directory belongs: every answer fails.
        try Data().write(to: bridge.appending(path: "antigravity/responses"))
        let body: JSONValue = [
            "id": "r1", "created": .double(Date().timeIntervalSince1970),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)), "hook": ["hookEventName": "PreToolUse"],
        ]
        try body.data().write(to: requests.appending(path: "r1.json"))
        var pending = integration.pendingRequests().makeAsyncIterator()
        #expect(await pending.next() == [])
        var problems = integration.problems().makeAsyncIterator()
        var problem: String?
        let deadline = Date().addingTimeInterval(8)
        while problem == nil, Date() < deadline { problem = await problems.next() ?? nil }
        #expect(problem?.hasPrefix("Approvals go to the terminal: ") == true)
        #expect(problem?.contains("responses") == true)
    }

    @Test func readsHerdrIntegrationStatus() {
        #expect(AntigravityIntegration.herdrState("""
        claude: current (v11) (/h/.claude/hooks/herdr-agent-state.sh)
        antigravity-cli: current (v4) (/h/.gemini/config/hooks/herdr-agent-state.sh)
        """) == .installed(path: "/h/.gemini/config/hooks/herdr-agent-state.sh"))
        #expect(AntigravityIntegration.herdrState("antigravity-cli: not installed (/h/x.sh)") == .missing)
        guard case .broken = AntigravityIntegration.herdrState("claude: current (v11) (/x)") else {
            Issue.record("a Herdr without the integration is not reported")
            return
        }
    }
}
