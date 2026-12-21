import AgentKit
import Foundation
import HerdrKit
import KeymapKit
@testable import HerdrViewUI
import ShellKit
import Testing

private func keys(_ text: String) -> [KeyChord] { ClaudeKeymap.parseKeystrokes(text) ?? [] }

/// Agent key actions reach the chat the focused split shows, not a chat the split keeps hidden, and only when the
/// integration of the chat has a keymap and the session has the capabilities of the action.
@MainActor struct WindowChatKeyTargetTests {
    @MainActor private final class Recorder {
        var routes: [AgentKeyAction] = []
        var sequences: [[KeyChord]] = []
        func target(kind: AgentKind? = .claude, capabilities: AgentCapabilities = []) -> ChatKeyTarget {
            let target = ChatKeyTarget()
            target.menu.agentKind = kind
            target.menu.capabilities = capabilities
            target.perform = { route, sequence, _ in
                self.routes.append(route)
                self.sequences.append(sequence)
                return .handled
            }
            return target
        }
    }

    @Test func hiddenChatRegisteringLaterKeepsShownChatAsTarget() throws {
        let model = WindowModel.restoredForTests()
        let split = model.layout.focusedSplit
        let shownPane = try #require(split.pane)
        let hiddenPane = try #require(model.services.session.snapshot.panes.map(\.id).first { $0 != shownPane })
        let shown = Recorder(), hidden = Recorder()
        let shownTarget = shown.target(), hiddenTarget = hidden.target()

        model.registerChatTarget(shownTarget, for: split.id, content: SplitContent(pane: shownPane, chat: true))
        model.registerChatTarget(hiddenTarget, for: split.id, content: SplitContent(pane: hiddenPane, chat: true))
        model.performAgentAction(.scroll(.top))

        #expect(shown.routes == [.scroll(.top)])
        #expect(hidden.routes.isEmpty)
    }

    /// The chat view cache keeps the chat of an earlier pane alive while the split shows a terminal; Ctrl+C in that
    /// terminal must not reach the earlier Claude pane.
    @Test func splitShowingTerminalRoutesNothingToEarlierChat() throws {
        let model = WindowModel.restoredForTests()
        let split = model.layout.focusedSplit
        let claudePane = try #require(split.pane)
        let shellPane = PaneID(rawValue: "w1:p1")
        let earlier = Recorder()
        let earlierTarget = earlier.target()

        model.registerChatTarget(earlierTarget, for: split.id, content: SplitContent(pane: claudePane, chat: true))
        model.show(shellPane)
        model.performAgentAction(.interrupt)

        #expect(model.layout.focusedSplit.pane == shellPane)
        #expect(earlier.routes.isEmpty)
        #expect(!model.hasFocusedChat)
    }

    @Test func keyboardFocusBelongsToFocusedSplitAndItsShownContent() throws {
        let model = WindowModel.restoredForTests()
        let split = model.layout.focusedSplit
        let claudePane = try #require(split.pane)
        let shellPane = PaneID(rawValue: "w1:p1")
        let chat = SplitContent(pane: claudePane, chat: true)
        let shell = SplitContent(pane: shellPane, chat: false)

        #expect(model.hasKeyboardFocus(split.id, content: chat))
        model.show(shellPane)
        #expect(!model.hasKeyboardFocus(split.id, content: chat))
        #expect(model.hasKeyboardFocus(split.id, content: shell))
        #expect(!model.hasKeyboardFocus(UUID(), content: shell))
    }

    /// The window model holds chat targets weakly; callers keep `target` alive.
    private func focusedChat(_ model: WindowModel, _ target: ChatKeyTarget) throws {
        let split = model.layout.focusedSplit
        let pane = try #require(split.pane)
        model.registerChatTarget(target, for: split.id, content: SplitContent(pane: pane, chat: true))
    }

    @Test func claudeChatRoutesBindingsItsSessionSupports() throws {
        let model = WindowModel.restoredForTests()
        let chat = Recorder()
        let target = chat.target(capabilities: [.cycleMode])
        try focusedChat(model, target)
        let shiftTab = keys("shift+tab")

        #expect(model.focusedAgentKeymap != nil)
        #expect(model.performAgentBinding("chat:cycleMode", sequence: shiftTab, promptFocused: true))
        #expect(chat.routes == [.cycleMode])
        #expect(chat.sequences == [shiftTab])
    }

    @Test func actionsMissingASessionCapabilityAreNotRouted() throws {
        let model = WindowModel.restoredForTests()
        let chat = Recorder()
        let target = chat.target(capabilities: [])
        try focusedChat(model, target)
        let shiftTab = keys("shift+tab")

        #expect(!model.performAgentBinding("chat:cycleMode", sequence: shiftTab, promptFocused: true))
        #expect(!model.performAgentBinding("chat:thinkingToggle", sequence: keys("meta+t"), promptFocused: true))
        model.performAgentAction(.sendKeys, named: "chat:thinkingToggle")
        // Actions that need no capability still run.
        #expect(model.performAgentBinding("history:previous", sequence: keys("up"), promptFocused: true))
        #expect(chat.routes == [.history(offset: -1)])
    }

    /// Send now (Ctrl+Enter in the chat keymap) reaches a session that sends now itself with the pressed keys; a terminal
    /// agent (Claude Code) gets the send-now keys of its own keymap, so a rebound chat key never reaches its terminal.
    @Test func sendNowCarriesTheAgentKeysOnlyForTerminalAgents() throws {
        let model = WindowModel.restoredForTests()
        let ctrlEnter = keys("ctrl+enter")
        let rebound = keys("alt+s")

        let codex = Recorder()
        let codexTarget = codex.target(kind: .codex, capabilities: [.sendNow, .terminalKeys])
        try focusedChat(model, codexTarget)
        #expect(model.performChatKey(.sendNow, sequence: rebound, promptFocused: true))
        #expect(codex.routes == [.sendNow])
        #expect(codex.sequences == [rebound])

        let claude = Recorder()
        let claudeTarget = claude.target(capabilities: [.terminalKeys])
        try focusedChat(model, claudeTarget)
        #expect(model.performChatKey(.sendNow, sequence: rebound, promptFocused: true))
        model.sendNowInFocusedChat()
        #expect(claude.routes == [.sendNow, .sendNow])
        #expect(claude.sequences == [ctrlEnter, ctrlEnter])
        // Claude Code bindings of `chat:sendNow` route to the same action with the pressed keys.
        #expect(model.performAgentBinding("chat:sendNow", sequence: keys("ctrl+x ctrl+s"), promptFocused: true))
        #expect(claude.sequences.last == keys("ctrl+x ctrl+s"))
    }

    /// An integration without an agent keymap (Codex) gets no agent key: Claude Code bindings never reach it.
    @Test func chatOfAgentWithoutKeymapGetsNoAgentKeys() throws {
        let model = WindowModel.restoredForTests()
        let chat = Recorder()
        let target = chat.target(kind: .codex, capabilities: [.cycleMode, .terminalKeys, .slashCommands, .interrupt])
        try focusedChat(model, target)
        let shiftTab = keys("shift+tab")

        #expect(model.focusedAgentKeymap == nil)
        #expect(!model.performAgentBinding("chat:cycleMode", sequence: shiftTab, promptFocused: true))
        #expect(chat.routes.isEmpty)
    }
}
