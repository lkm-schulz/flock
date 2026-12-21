import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct CodexThreadResolverTests {
    private let a = "01a2407e-49e2-7072-9c2b-3f832d1b4a26"
    private let b = "01a24082-9a2b-73d2-90cc-8dff493f9a5e"
    private let c = "01a24084-41c8-7a03-9399-b14f71fd443a"
    private let start = Date(timeIntervalSince1970: 1_000)

    private func pane(
        _ id: String, title: String? = nil, cwd: String? = "/w", herdr: String? = nil, own: String? = nil, detected: Date? = nil
    ) -> CodexThreadResolver.PaneInput {
        .init(pane: PaneID(rawValue: id), terminalTitle: title, cwd: cwd, herdrSession: herdr, ownReport: own, detected: detected)
    }

    private func thread(_ id: String, cwd: String = "/w", created: Double = 0) -> CodexThreadResolver.LoadedThread {
        .init(id: id, cwd: cwd, created: Date(timeIntervalSince1970: created))
    }

    @Test func titleWinsOverHerdrAndDirectory() {
        let result = CodexThreadResolver.resolve(
            [pane("p1", title: "Working | proj | \(b)", herdr: a)], loaded: [thread(a), thread(b)]
        )
        #expect(result[PaneID(rawValue: "p1")] == .thread(b, source: .title))
    }

    @Test func shortenedTitleMatchesByUniquePrefix() {
        let result = CodexThreadResolver.resolve([pane("p1", title: "proj | 01a24082-9a2b-73d2…")], loaded: [thread(a), thread(b)])
        #expect(result[PaneID(rawValue: "p1")] == .thread(b, source: .title))
    }

    @Test func fullTitleIDOfUnloadedThreadStillResolves() {
        let result = CodexThreadResolver.resolve([pane("p1", title: "proj | \(c)")], loaded: [thread(a)])
        #expect(result[PaneID(rawValue: "p1")] == .thread(c, source: .title))
    }

    @Test func shortenedTitleOfUnloadedThreadNeverFallsBackToAnotherThread() {
        // An embedded TUI next to a stale loaded thread in the same directory, which an earlier match reported.
        let embedded = pane("p1", title: "work | 01a24084-41c8-7a03-9399-b14f7...", herdr: a, own: a)
        let unknown = CodexThreadResolver.resolve([embedded], loaded: [thread(a)])
        #expect(unknown[PaneID(rawValue: "p1")]?.threadID == nil)
        let fromRollout = CodexThreadResolver.resolve([embedded], loaded: [thread(a)]) { prefix in Set([c].filter { $0.hasPrefix(prefix) }) }
        #expect(fromRollout[PaneID(rawValue: "p1")] == .thread(c, source: .title))
        let fromHerdr = CodexThreadResolver.resolve([pane("p1", title: "work | 01a24084-41c8-7a03-9399-b14f7...", herdr: c)], loaded: [thread(a)])
        #expect(fromHerdr[PaneID(rawValue: "p1")] == .thread(c, source: .herdr))
    }

    /// Codex shortens the thread id of the title to 29 characters; two threads started in the same millisecond can
    /// share them. A prefix maps a pane only when one thread, loaded or recorded, carries it.
    @Test func shortenedTitleMatchesOnlyAThreadUniqueAmongAllThreads() {
        let title = "work | 01a24084-41c8-7a03-9399-b14f7..."
        let twin = "01a24084-41c8-7a03-9399-b14f7aaaaaaa"
        let rollouts = { (prefix: String) in Set([c, twin].filter { $0.hasPrefix(prefix) }) }
        let loadedAndRecorded = CodexThreadResolver.resolve([pane("p1", title: title)], loaded: [thread(c)], unloaded: rollouts)
        #expect(loadedAndRecorded[PaneID(rawValue: "p1")] == .unresolved(reason: CodexThreadResolver.ambiguousPrefixReason("01a24084-41c8-7a03-9399-b14f7")))
        let recordedOnly = CodexThreadResolver.resolve([pane("p1", title: title)], loaded: [], unloaded: rollouts)
        #expect(recordedOnly[PaneID(rawValue: "p1")]?.threadID == nil)
        let herdrAndRecorded = CodexThreadResolver.resolve(
            [pane("p1", title: title, herdr: twin)], loaded: [], unloaded: { prefix in Set([c].filter { $0.hasPrefix(prefix) }) }
        )
        #expect(herdrAndRecorded[PaneID(rawValue: "p1")]?.threadID == nil)
        let sameThreadEverywhere = CodexThreadResolver.resolve(
            [pane("p1", title: title, herdr: c)], loaded: [thread(c)], unloaded: { prefix in Set([c].filter { $0.hasPrefix(prefix) }) }
        )
        #expect(sameThreadEverywhere[PaneID(rawValue: "p1")] == .thread(c, source: .title))
    }

    @Test func herdrSessionUsedUnlessItIsOurOwnReport() {
        let fromHerdr = CodexThreadResolver.resolve([pane("p1", herdr: a)], loaded: [thread(a), thread(b)])
        #expect(fromHerdr[PaneID(rawValue: "p1")] == .thread(a, source: .herdr))
        // After `/new` our stale report must not pin the pane; the directory finds the new thread.
        let stale = CodexThreadResolver.resolve(
            [pane("p1", herdr: a, own: a, detected: start)], loaded: [thread(a, created: 500), thread(b, created: 2_000)]
        )
        #expect(stale[PaneID(rawValue: "p1")] == .thread(b, source: .directory))
    }

    @Test func directoryMatchSkipsThreadsClaimedByOtherPanes() {
        let result = CodexThreadResolver.resolve(
            [pane("p1", title: "x | \(a)"), pane("p2")], loaded: [thread(a), thread(b), thread(c, cwd: "/other")]
        )
        #expect(result[PaneID(rawValue: "p2")] == .thread(b, source: .directory))
    }

    @Test func privatePrefixAndTrailingSlashAreTheSameDirectory() {
        let result = CodexThreadResolver.resolve([pane("p1", cwd: "/private/w/")], loaded: [thread(a, cwd: "/w")])
        #expect(result[PaneID(rawValue: "p1")] == .thread(a, source: .directory))
    }

    @Test func severalCandidatesNeedOneStartedAfterDetection() {
        let loaded = [thread(a, created: 500), thread(b, created: 2_000)]
        let one = CodexThreadResolver.resolve([pane("p1", detected: start)], loaded: loaded)
        #expect(one[PaneID(rawValue: "p1")] == .thread(b, source: .directory))
        let none = CodexThreadResolver.resolve([pane("p1", detected: Date(timeIntervalSince1970: 3_000))], loaded: loaded)
        #expect(none[PaneID(rawValue: "p1")] == .unresolved(reason: CodexThreadResolver.ambiguityReason("/w")))
    }

    @Test func twoPanesNeverShareTheOneThreadOfTheirDirectory() {
        let result = CodexThreadResolver.resolve([pane("p1"), pane("p2")], loaded: [thread(a)])
        #expect(result[PaneID(rawValue: "p1")] == .unresolved(reason: CodexThreadResolver.ambiguityReason("/w")))
        #expect(result[PaneID(rawValue: "p2")] == .unresolved(reason: CodexThreadResolver.ambiguityReason("/w")))
    }

    /// p1 runs a thread from before its detection; the thread started after p2 showed up may belong to either pane.
    @Test func threadStartedAfterTwoDetectionsMatchesNeitherPane() {
        let loaded = [thread(a, created: 500), thread(b, created: 2_000)]
        let result = CodexThreadResolver.resolve(
            [pane("p1", detected: start), pane("p2", detected: Date(timeIntervalSince1970: 1_500))], loaded: loaded
        )
        #expect(result[PaneID(rawValue: "p1")]?.threadID == nil)
        #expect(result[PaneID(rawValue: "p2")]?.threadID == nil)
    }

    /// A pane already running when HerdrView started has no known detection time, so no thread is newer than it.
    @Test func paneWithUnknownDetectionBlocksTheTimeRule() {
        let loaded = [thread(a, created: 500), thread(b, created: 2_000)]
        let result = CodexThreadResolver.resolve(
            [pane("p1", detected: nil), pane("p2", detected: Date(timeIntervalSince1970: 1_500))], loaded: loaded
        )
        #expect(result[PaneID(rawValue: "p2")]?.threadID == nil)
        #expect(result[PaneID(rawValue: "p1")]?.threadID == nil)
    }

    @Test func unresolvedReasons() {
        let empty = CodexThreadResolver.resolve([pane("p1")], loaded: [])
        guard case let .unresolved(reason)? = empty[PaneID(rawValue: "p1")] else { Issue.record("expected unresolved"); return }
        #expect(reason.contains("/w"))
        let noCwd = CodexThreadResolver.resolve([pane("p1", cwd: nil)], loaded: [thread(a)])
        #expect(noCwd[PaneID(rawValue: "p1")]?.threadID == nil)
    }
}

@Suite struct TerminalTitleTests {
    @Test func findsFullAndShortenedIDs() {
        #expect(TerminalTitle.threadID(in: "⠋ Working | proj | 01a2407e-49e2-7072-9c2b-3f832d1b4a26")
            == .init(prefix: "01a2407e-49e2-7072-9c2b-3f832d1b4a26", isComplete: true))
        #expect(TerminalTitle.threadID(in: "proj | 01a2407e-49e2-70...") == .init(prefix: "01a2407e-49e2-70", isComplete: false))
        #expect(TerminalTitle.threadID(in: "proj | deadbeef") == nil)
        #expect(TerminalTitle.threadID(in: "proj | 01a2407e-49e2-7072-9c2b") == nil)
    }

    @Test func displayTitleDropsIDAndAttentionMarker() {
        let id = "01a2407e-49e2-7072-9c2b-3f832d1b4a26"
        #expect(TerminalTitle.displayTitle("Working | proj | \(id)") == "Working | proj")
        #expect(TerminalTitle.displayTitle("[ . ] Action Required | Fix parser | proj | \(id)") == "Fix parser | proj")
        #expect(TerminalTitle.displayTitle("[ ! ] Action Required | proj | 01a2407e-49e2-70...") == "proj")
        #expect(TerminalTitle.displayTitle("Fix parser | proj") == "Fix parser | proj")
    }
}

@Suite struct TerminalTitleConfigTests {
    private func edited(_ text: String) -> String? {
        if case let .updated(result) = TerminalTitleConfig.edit(text) { result } else { nil }
    }

    @Test func emptyFileGetsTUITable() {
        #expect(edited("") == "[tui]\nterminal_title = [\"activity\", \"thread-name\", \"project-name\", \"thread-id\"]\n")
    }

    @Test func appendsTUITableAfterOtherContent() {
        let text = "model = \"o5\" # pinned\n\n[projects.\"/w\"]\ntrust_level = \"trusted\"\n"
        #expect(edited(text) == """
        model = "o5" # pinned

        [projects."/w"]
        trust_level = "trusted"

        [tui]
        terminal_title = ["activity", "thread-name", "project-name", "thread-id"]

        """)
    }

    @Test func insertsIntoExistingTUIBeforeNextTableKeepingItsComment() {
        let text = "[tui]\nanimations = false\n\n# notices\n[tui.notices]\nx = 1\n"
        #expect(edited(text) == """
        [tui]
        animations = false
        terminal_title = ["activity", "thread-name", "project-name", "thread-id"]

        # notices
        [tui.notices]
        x = 1

        """)
    }

    @Test func appendsToSingleLineArrayKeepingComment() {
        let text = "[tui]\nterminal_title = [\"activity\", \"project-name\"] # mine\n"
        #expect(edited(text) == "[tui]\nterminal_title = [\"activity\", \"project-name\", \"thread-id\"] # mine\n")
    }

    @Test func explicitEmptyTitleIsLeftToTheUser() throws {
        for text in ["[tui]\nterminal_title = []\n", "[tui]\nterminal_title = [\n]\n"] {
            guard case let .refused(reason) = TerminalTitleConfig.edit(text) else {
                Issue.record("edited: \(text)")
                continue
            }
            #expect(reason.contains("[]"))
        }
    }

    @Test func appendsToMultiLineArray() {
        let text = "[tui]\nterminal_title = [\n  \"activity\", # spinner\n  'project-name'\n]\n"
        #expect(edited(text) == "[tui]\nterminal_title = [\n  \"activity\", # spinner\n  'project-name',\n  \"thread-id\",\n]\n")
    }

    @Test func handlesDottedKeys() {
        #expect(edited("tui.terminal_title = [\"activity\"]\n") == "tui.terminal_title = [\"activity\", \"thread-id\"]\n")
        #expect(edited("tui.animations = false\nmodel = \"x\"\n")
            == "tui.animations = false\ntui.terminal_title = [\"activity\", \"thread-name\", \"project-name\", \"thread-id\"]\nmodel = \"x\"\n")
    }

    @Test func presentIDIsUnchanged() {
        #expect(TerminalTitleConfig.edit("[tui]\nterminal_title = [\"thread-id\"]\n") == .unchanged)
    }

    @Test func refusesFormsItCannotEditSafely() {
        for text in ["tui = { animations = false }\n", "[tui]\nterminal_title = \"activity\"\n", "[tui]\n[tui]\n"] {
            guard case .refused = TerminalTitleConfig.edit(text) else { Issue.record("not refused: \(text)"); continue }
        }
    }

    @Test func applyWritesAtomicallyWithOneBackup() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let config = TerminalTitleConfig.configURL(codexHome: home)
        try Data("model = \"x\"\n".utf8).write(to: config)
        #expect(TerminalTitleConfig.status(codexHome: home) == .missing)
        #expect(try TerminalTitleConfig.apply(codexHome: home))
        #expect(TerminalTitleConfig.status(codexHome: home) == .installed)
        #expect(try !TerminalTitleConfig.apply(codexHome: home))
        let backup = URL(filePath: config.path + ".herdr-view.bak")
        #expect(try String(contentsOf: backup, encoding: .utf8) == "model = \"x\"\n")
        try Data("[tui]\nterminal_title = [\"activity\"]\n".utf8).write(to: config)
        _ = try TerminalTitleConfig.apply(codexHome: home)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "model = \"x\"\n")
    }

    @Test func applyEditsTheTargetOfASymlinkKeepingItsMode() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "codex-link-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let home = root.appending(path: "home")
        let dotfiles = root.appending(path: "dotfiles")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appending(path: "config.toml")
        try Data("model = \"x\"\n".utf8).write(to: target)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let config = TerminalTitleConfig.configURL(codexHome: home)
        try manager.createSymbolicLink(atPath: config.path, withDestinationPath: target.path)

        #expect(try TerminalTitleConfig.apply(codexHome: home))

        #expect(try manager.destinationOfSymbolicLink(atPath: config.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8).contains("\"thread-id\""))
        #expect(try manager.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o600)
        let backup = target.path + ".herdr-view.bak"
        #expect(try manager.attributesOfItem(atPath: backup)[.type] as? FileAttributeType == .typeRegular)
        #expect(try manager.attributesOfItem(atPath: backup)[.posixPermissions] as? Int == 0o600)
        #expect(try String(contentsOf: URL(filePath: backup), encoding: .utf8) == "model = \"x\"\n")
    }

    @Test func applyRedoesTheEditWhenTheFileChangesMeanwhile() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let config = TerminalTitleConfig.configURL(codexHome: home)
        try Data("model = \"x\"\n".utf8).write(to: config)
        var writes = 0
        #expect(try TerminalTitleConfig.apply(codexHome: home) {
            writes += 1
            if writes == 1 { try? Data("model = \"y\"\n".utf8).write(to: config) }
        })
        let text = try String(contentsOf: config, encoding: .utf8)
        #expect(text.hasPrefix("model = \"y\"\n"))
        #expect(text.contains("\"thread-id\""))
        #expect(writes == 2)
    }
}

@Suite struct RolloutParserTests {
    @Test func contextWindowSurvivesPartialRolloutUsage() {
        var parser = RolloutParser()
        let records = #"""
        {"type":"turn_context","payload":{"model":"original"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":1000,"last_token_usage":{"total_tokens":900}}}}
        {"type":"compacted","payload":{}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100}}}}

        """#
        _ = parser.consume(Data(records.utf8))
        #expect(parser.status.contextWindowSize == 1000)
        #expect(parser.status.contextUsedPercentage == 10)
        _ = parser.consume(Data((#"{"type":"turn_context","payload":{"model":"other"}}"# + "\n").utf8))
        #expect(parser.status.contextWindowSize == nil)
        #expect(parser.status.contextUsedPercentage == nil)
    }

    @Test func embeddedRolloutYieldsPromptReplyAndTurnEnd() throws {
        let data = try Fixture.data("rollout-embedded", extension: "jsonl")
        var parser = RolloutParser()
        let split = data.count / 2
        let first = parser.consume(data.prefix(split))
        let second = parser.consume(data.suffix(from: split))
        #expect(first.count + second.count == parser.items.count)
        let contents = parser.items.map(\.content)
        guard contents.count == 3, case let .userPrompt(prompt) = contents[0], case let .assistantText(text) = contents[1],
              case let .turnEnded(end) = contents[2] else {
            Issue.record("unexpected items \(contents)"); return
        }
        #expect(prompt.text == "embedded hello")
        #expect(prompt.clientID == "20db0c40-d2b6-4e48-9b1c-ca50fac889b1")
        #expect(text == "echo: embedded hello")
        #expect(end.durationMilliseconds == 38)
        let endTime = try #require(parser.items.last?.timestamp)
        #expect(parser.status.idleSince == endTime)
        #expect(parser.status.contextTokens == 1050)
        #expect(parser.status.currentDirectory == "/private/tmp/cxlab/work")
    }

    @Test func locatesRolloutFilesAndTheirThreads() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appending(path: "sessions/2026/12/04")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let thread = "01a24082-9a2b-73d2-90cc-8dff493f9a5e"
        let file = day.appending(path: "rollout-2026-12-04T10-03-50-\(thread).jsonl")
        try Data().write(to: file)
        #expect(RolloutSession.rolloutFile(thread: thread, codexHome: home)?.lastPathComponent == file.lastPathComponent)
        #expect(RolloutSession.rolloutFile(thread: "01a24082-9a2b-73d2-90cc-8dff493f9a5f", codexHome: home) == nil)
        #expect(RolloutSession.threadIDs(codexHome: home) == [thread])
    }
    @Test func unreadableRolloutFailsWithTheOpenError() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appending(path: "sessions/2026/12/04")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let thread = "01a24082-9a2b-73d2-90cc-8dff493f9a5e"
        let file = day.appending(path: "rollout-2026-12-04T10-03-50-\(thread).jsonl")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let session = RolloutSession(
            id: AgentSessionID(kind: "codex", value: thread), pane: PaneID(rawValue: "w1:p1"), codexHome: home,
            pollInterval: .milliseconds(10)
        )
        do {
            for try await _ in session.conversation() {}
            Issue.record("conversation ended without error")
        } catch let AgentError.unavailable(reason) {
            #expect(reason.contains(file.lastPathComponent))
            #expect(!reason.hasPrefix("No rollout file"))
        }
    }
}
