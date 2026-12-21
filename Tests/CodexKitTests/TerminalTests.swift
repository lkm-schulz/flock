import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import KeymapKit
import Synchronization
import TestSupport
import Testing

/// Pane screens of the Codex 0.177.4 TUI, captured with `pane.read` `format: "ansi"` (`Fixtures/tui-*.ansi`).
private func screen(_ name: String) throws -> String {
    try #require(String(data: Fixture.data("tui-\(name)", extension: "ansi"), encoding: .utf8))
}

@Suite struct CodexScreenTests {
    @Test func emptyComposerShowsPlaceholderOnly() throws {
        let parsed = CodexScreen(ansi: try screen("empty"))
        #expect(parsed.composer == CodexScreen.Composer(rows: [], isClipped: false))
        #expect(parsed.footer.last?.contains("← for agents") == true)
        #expect(!parsed.isRewindPrimed)
        #expect(!parsed.isBrowsingTranscript)
        #expect(parsed.collaborationMode == "default")
    }

    @Test func typedRowsKeepIndentationAndBlankRows() throws {
        let composer = try #require(CodexScreen(ansi: try screen("typed")).composer)
        #expect(composer.rows == ["hello there", "  indented line", "", "after blank"])
        #expect(!composer.isClipped)
        #expect(!composer.hasPlaceholders)
    }

    @Test func rewindFooters() throws {
        let primed = CodexScreen(ansi: try screen("primed"))
        #expect(primed.isRewindPrimed && !primed.isBrowsingTranscript)
        let browsing = CodexScreen(ansi: try screen("browsing"))
        #expect(browsing.isBrowsingTranscript && !browsing.isRewindPrimed)
        #expect(browsing.composer?.isEmpty == true)
        let rewound = CodexScreen(ansi: try screen("rewound"))
        #expect(!rewound.isBrowsingTranscript)
        #expect(rewound.composer?.rows == ["second prompt"])
    }

    @Test func tallInputIsClipped() throws {
        let composer = try #require(CodexScreen(ansi: try screen("tall")).composer)
        #expect(composer.isClipped)
        #expect(composer.rows.first == "line 4")
        #expect(composer.rows.last == "line 26")
    }

    @Test func pastedContentShowsAsPlaceholder() throws {
        let composer = try #require(CodexScreen(ansi: try screen("paste")).composer)
        #expect(composer.rows == ["lead [Pasted Content 1500 chars]"])
        #expect(composer.hasPlaceholders)
    }

    @Test func planModeFromFooter() throws {
        #expect(CodexScreen(ansi: try screen("plan")).collaborationMode == "plan")
    }

    /// Views replace the composer; `/diff` and `/agents` side panels cut the rule lines with `│`.
    @Test(arguments: ["agents", "config", "diff", "keymap", "model", "permissions", "resume", "review", "status", "statusline", "theme"])
    func viewsHideTheComposer(_ name: String) throws {
        let parsed = CodexScreen(ansi: try screen(name))
        #expect(parsed.composer == nil)
        #expect(parsed.collaborationMode == nil)
        #expect(CodexTerminal.dialogShows(.command(SlashCommand(name)), screen: parsed))
        #expect(!CodexTerminal.dialogShows(.rewind, screen: parsed))
    }

    @Test func dialogDetection() throws {
        let browsing = CodexScreen(ansi: try screen("browsing"))
        #expect(CodexTerminal.dialogShows(.rewind, screen: browsing))
        #expect(!CodexTerminal.dialogShows(.command(SlashCommand("status")), screen: browsing))
        #expect(!CodexTerminal.dialogShows(.rewind, screen: CodexScreen(ansi: try screen("primed"))))
        #expect(!CodexTerminal.dialogShows(.pendingRequest, screen: CodexScreen(ansi: try screen("empty"))))
    }

    @Test func plainTextReadTellsViewsToo() throws {
        let plain = try screen("status").replacing(#/\x1B\[[0-9;]*m/#, with: "")
        #expect(CodexTerminal.dialogShows(.command(SlashCommand("status")), screen: CodexScreen(ansi: plain)))
    }
}

@Suite struct ComposerTakeoverTests {
    private func composer(_ rows: [String], clipped: Bool = false) -> CodexScreen.Composer {
        CodexScreen.Composer(rows: rows, isClipped: clipped)
    }

    @Test func matchIgnoresSoftWrapsAndPrefersTheLatest() throws {
        let prompts = [(id: "a", text: "fix the parser"), (id: "b", text: "fix the\nparser")]
        let taken = try composer(["fix the", "parser"]).takeover(prompts: prompts)
        #expect(taken == .init(text: "fix the\nparser"))
    }

    @Test func unmatchedTextAsShown() throws {
        let taken = try composer(["new idea", "second row"]).takeover(prompts: [(id: "a", text: "other")])
        #expect(taken == .init(text: "new idea\nsecond row"))
        #expect(try composer([]).takeover(prompts: []) == nil)
    }

    @Test func placeholderStandsForItsCharacterCount() throws {
        let pasted = String(repeating: "x", count: 1500)
        let prompts = [(id: "p", text: "lead " + pasted)]
        let taken = try composer(["lead [Pasted Content 1500 chars]"]).takeover(prompts: prompts)
        #expect(taken?.text == "lead " + pasted)
        #expect(throws: CodexTerminalError.unreadableComposer) {
            try composer(["lead [Pasted Content 10 chars]"]).takeover(prompts: prompts)
        }
    }

    /// The regex engine traps on a quantifier bound from 100000; such a paste matches without bound.
    @Test func largePasteMatchesWithoutTrapping() throws {
        let pasted = String(repeating: "y", count: 150_000)
        let prompts = [(id: "p", text: "lead " + pasted)]
        #expect(try composer(["lead [Pasted Content 150000 chars]"]).takeover(prompts: prompts)?.text == "lead " + pasted)
        #expect(throws: CodexTerminalError.unreadableComposer) {
            try composer(["other [Pasted Content 99999999999999999999999 chars]"]).takeover(prompts: prompts)
        }
    }

    @Test func clippedInputNeedsAMatch() throws {
        let full = (1...26).map { "line \($0)" }.joined(separator: "\n")
        let clipped = composer((4...26).map { "line \($0)" }, clipped: true)
        #expect(throws: CodexTerminalError.unreadableComposer) { try clipped.takeover(prompts: []) }
        // A clipped composer shows the end of the text only; it matches no prompt.
        #expect(throws: CodexTerminalError.unreadableComposer) { try clipped.takeover(prompts: [(id: "p", text: full)]) }
    }
}

@Suite struct CodexTerminalTests {
    /// Herdr double: `pane.read` answers the current screen, `pane.send_keys` may switch it.
    private final class Pane: Sendable {
        private final class State: Sendable {
            let value: Mutex<(screen: String, onKeys: [String: String])>
            init(_ screen: String, _ onKeys: [String: String]) { value = Mutex((screen, onKeys)) }
        }

        let transport = FakeHerdrTransport()

        init(screen: String, onKeys: [String: String] = [:]) {
            let state = State(screen, onKeys)
            transport.setHandler { request in
                switch request.method {
                case "pane.read":
                    return ["read": ["text": .string(state.value.withLock { $0.screen })]]
                case "pane.send_keys":
                    let keys = request.params["keys"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " ") ?? ""
                    state.value.withLock { state in if let next = state.onKeys[keys] { state.screen = next } }
                    return .null
                default:
                    return .null
                }
            }
        }

        var sent: [[String]] {
            transport.requests.filter { $0.method == "pane.send_keys" }.map { $0.params["keys"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        }

        var terminal: CodexTerminal {
            CodexTerminal(transport: transport, pollInterval: .milliseconds(5), settleTimeout: .milliseconds(200))
        }
    }

    private let pane = PaneID(rawValue: "w1:p1")

    @Test func rewindSendsTheMissingEscapes() async throws {
        let idle = Pane(screen: try screen("empty"))
        try await idle.terminal.openDialog(.rewind, in: pane)
        #expect(idle.sent == [["esc", "esc"]])
        let primed = Pane(screen: try screen("primed"))
        try await primed.terminal.openDialog(.rewind, in: pane)
        #expect(primed.sent == [["esc"]])
        let browsing = Pane(screen: try screen("browsing"))
        try await browsing.terminal.openDialog(.rewind, in: pane)
        #expect(browsing.sent.isEmpty)
    }

    /// A `pane.read` reply without screen text is no empty screen: the rewind sends no Esc into an unknown screen.
    @Test func unreadableScreenSendsNoKeys() async throws {
        let fake = Pane(screen: "")
        fake.transport.setHandler { request in request.method == "pane.read" ? ["read": [:]] : .null }
        await #expect(throws: HerdrError.self) { try await fake.terminal.openDialog(.rewind, in: pane) }
        #expect(fake.sent.isEmpty)
    }

    @Test func commandGoesThroughAgentPrompt() async throws {
        let fake = Pane(screen: try screen("empty"))
        try await fake.terminal.openDialog(.command(SlashCommand("status")), in: pane)
        let prompt = try #require(fake.transport.requests.first { $0.method == "agent.prompt" })
        #expect(prompt.params["text"]?.stringValue == "/status")
    }

    /// A command typed into a view, the rewind picker or a filled composer would act on that, not run.
    @Test func commandNeedsAnEmptyComposer() async throws {
        for (name, error) in [("status", CodexTerminalError.composerHidden), ("browsing", .composerHidden), ("typed", .composerNotEmpty)] {
            let fake = Pane(screen: try screen(name))
            await #expect(throws: error) { try await fake.terminal.openDialog(.command(SlashCommand("pwd")), in: pane) }
            #expect(!fake.transport.requests.contains { $0.method == "agent.prompt" })
        }
    }

    @Test func clearSendsOneCtrlCOnlyWithText() async throws {
        let empty = Pane(screen: try screen("empty"))
        try await empty.terminal.clear(pane)
        #expect(empty.sent.isEmpty)
        let typed = Pane(screen: try screen("typed"), onKeys: ["ctrl+c": try screen("empty")])
        try await typed.terminal.clear(pane)
        #expect(typed.sent == [["ctrl+c"]])
        let stuck = Pane(screen: try screen("typed"))
        await #expect(throws: CodexTerminalError.composerNotCleared) { try await stuck.terminal.clear(pane) }
        #expect(stuck.sent == [["ctrl+c"]])
        // A view hides the composer: nothing to clear, and Ctrl+C there could reach the view.
        let view = Pane(screen: try screen("status"))
        try await view.terminal.clear(pane)
        #expect(view.sent.isEmpty)
    }

    @Test func draftMatchesKnownPrompts() async throws {
        let fake = Pane(screen: try screen("rewound"))
        let draft = try await fake.terminal.draft(in: pane, prompts: [(id: "p2", text: "second prompt")])
        #expect(draft == TerminalDraft(text: "second prompt", rows: ["second prompt"]))
        #expect(try await Pane(screen: try screen("status")).terminal.draft(in: pane, prompts: []) == nil)
    }

    @Test func cycleModeReturnsTheModeShownAfter() async throws {
        let fake = Pane(screen: try screen("empty"), onKeys: ["shift+tab": try screen("plan")])
        #expect(try await fake.terminal.cycleMode(pressing: [.shiftTab], in: pane) == "plan")
        #expect(fake.sent == [["shift+tab"]])
        let unchanged = Pane(screen: try screen("empty"))
        #expect(try await unchanged.terminal.cycleMode(pressing: [.shiftTab], in: pane) == nil)
    }
}

@Suite struct CodexAgentKeymapTests {
    private let start = ContinuousClock.now

    @Test func fixedKeysRouteFirst() {
        let keymap = AgentKeymap(codex: .defaults)
        var matcher = keymap.matcher()
        let esc = KeyChord(.esc), shiftTab = KeyChord(.tab, modifiers: .shift)
        // `chat.interrupt_turn` is Esc too; the fixed backtrack wins.
        #expect(matcher.handle(esc, at: start) == .matched(CodexKeyAction.backtrack, sequence: [esc]))
        #expect(matcher.handle(shiftTab, at: start) == .matched(CodexKeyAction.cycleCollaborationMode, sequence: [shiftTab]))
        let all: AgentCapabilities = [.cycleMode, .terminalDialogs, .terminalKeys]
        #expect(keymap.action(named: CodexKeyAction.backtrack, capabilities: []) == .cancel)
        #expect(keymap.action(named: CodexKeyAction.cycleCollaborationMode, capabilities: all) == .cycleMode)
        // A session without the TUI (read-only placement) keeps Shift+Tab in the prompt.
        #expect(keymap.action(named: CodexKeyAction.cycleCollaborationMode, capabilities: []) == nil)
    }

    @Test func mirroredActionsFollowTheConfig() {
        let keymap = AgentKeymap(codex: CodexKeymap(configTOML: """
        [tui.keymap.global]
        open_external_editor = "ctrl-x ctrl-e"
        [tui.keymap.editor]
        move_up = "alt-k"
        """), configPath: "~/.codex/config.toml")
        var matcher = keymap.matcher()
        let ctrlX = KeyChord(.character("x"), modifiers: .ctrl), ctrlE = KeyChord(.character("e"), modifiers: .ctrl)
        #expect(matcher.handle(ctrlX, at: start) == .pending)
        #expect(matcher.handle(ctrlE, at: start) == .matched(CodexKeyAction.openExternalEditor, sequence: [ctrlX, ctrlE]))
        #expect(keymap.action(named: CodexKeyAction.openExternalEditor, capabilities: []) == .externalEditor)
        #expect(keymap.sequences(named: "editor.move_up") == [[KeyChord(.character("k"), modifiers: .alt)]])
        #expect(keymap.action(named: "editor.move_up", capabilities: []) == .history(offset: -1))
        #expect(keymap.action(named: "editor.move_down", capabilities: []) == .history(offset: 1))
        // Unmirrored actions stay listed without an action, so their keys reach the prompt.
        #expect(keymap.bindings.contains { $0.name == "composer.submit" && $0.action == nil && $0.isActive })
        #expect(keymap.chordTimeout == .seconds(1))
        #expect(keymap.menuItems.map(\.name) == [CodexKeyAction.cycleCollaborationMode, CodexKeyAction.openExternalEditor])
    }

    /// A rebound `chat.interrupt_turn` stops a running turn; a session that cannot interrupt gets no route.
    @Test func reboundInterruptTurnInterrupts() {
        let keymap = AgentKeymap(codex: CodexKeymap(configTOML: "[tui.keymap.chat]\ninterrupt_turn = \"ctrl-g\"\n"))
        var matcher = keymap.matcher()
        let ctrlG = KeyChord(.character("g"), modifiers: .ctrl)
        #expect(matcher.handle(ctrlG, at: start) == .matched("chat.interrupt_turn", sequence: [ctrlG]))
        #expect(keymap.action(named: "chat.interrupt_turn", capabilities: [.interrupt]) == .interruptTurn)
        #expect(keymap.action(named: "chat.interrupt_turn", capabilities: []) == nil)
    }

    @Test func issuesPassThrough() {
        let keymap = AgentKeymap(codex: CodexKeymap(configTOML: "[tui.keymap.global]\ncopy = \"ctrl-c\"\n"))
        #expect(keymap.issues.count == 1)
        #expect(keymap.error == nil)
    }

    @Test(.timeLimit(.minutes(1))) func integrationFollowsConfigToml() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let client = CodexClient(transport: FakeCodexTransport(), orphanedDaemon: { nil }, log: { _ in })
        defer { client.stop() }
        let integration = CodexIntegration(codexHome: home, client: client, herdr: nil)
        let source = try #require(integration.keymaps)
        #expect(source.defaults == AgentKeymap(codex: .defaults, configPath: source.defaults.configPath))
        #expect(source.defaults.configPath.hasSuffix("/config.toml"))
        var iterator = source.keymaps().makeAsyncIterator()
        #expect(try await iterator.next() == source.defaults)
        try Data("[tui.keymap.global]\nopen_external_editor = \"f6\"\n".utf8)
            .write(to: home.appending(path: "config.toml"), options: .atomic)
        let changed = try #require(try await iterator.next())
        #expect(changed.sequences(named: CodexKeyAction.openExternalEditor) == [[KeyChord(.function(6))]])
    }
}
