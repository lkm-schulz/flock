import AgentKit
import ClaudeKit
import Testing

@Suite struct TUIDialogTests {
    @Test func dialogCommandsWithoutArgumentsOpenADialog() {
        #expect(SlashCommand("resume").opensTUIDialog)
        #expect(SlashCommand("rewind").opensTUIDialog)
        #expect(SlashCommand("model").opensTUIDialog)
        #expect(!SlashCommand("model", arguments: "haiku").opensTUIDialog)
        #expect(!SlashCommand("resume", arguments: "alpha").opensTUIDialog)
        #expect(SlashCommand("diff").opensTUIDialog)
        #expect(SlashCommand("diff").opensDiffPanel)
        #expect(!SlashCommand("model").opensDiffPanel)
        #expect(!SlashCommand("compact").opensTUIDialog)
    }

    /// Plain screen read of Claude Code 2.1.327 with the panel open, shortened.
    @Test func diffPanelShowsByItsHeader() {
        let open = """
              32                                                  │                                ✕
              33                                                  │                   /diff to close
            ❯ /diff                                               │+2 files edited before this session (show)
              ⎿  Diff panel shown                                 │
            ───────────────────────────────────────────────────────────────────────────────────
            ❯
            """
        let closed = """
            ❯ /diff
              ⎿  Diff panel hidden
            ───────────────────────────────────────────────────────────────────────────────────
            ❯
            """
        #expect(DiffPanel.shows(screen: open))
        #expect(!DiffPanel.shows(screen: closed))
    }
}
