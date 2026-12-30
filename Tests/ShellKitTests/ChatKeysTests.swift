import Foundation
import KeymapKit
@testable import ShellKit
import Testing

private func keys(_ text: String) -> [KeyChord] {
    guard let sequence = ClaudeKeymap.parseKeystrokes(text) else { preconditionFailure("bad keystrokes \(text)") }
    return sequence
}

private func key(_ text: String) -> KeyChord { keys(text)[0] }

/// Contexts of a Claude Code chat split, as ClaudeKit routes them; the dispatcher policy is the same for any agent.
private let chatContexts: [ClaudeKeyContext] = [.chat, .task, .global]

private typealias Dispatcher = WindowKeyDispatcher<ClaudeKeyAction>

@Suite struct KeyChordNameTests {
    @Test func forwardedSequenceUsesHerdrKeyNames() {
        #expect(keys("ctrl+x ctrl+s").map(\.description) == ["ctrl+x", "ctrl+s"])
        #expect(keys("meta+t").map(\.description) == ["alt+t"])
        #expect(keys("shift+tab").map(\.description) == ["shift+tab"])
    }
}

@Suite struct WindowKeyDispatcherTests {
    /// Herdr binds the prefix (ctrl+b), `ctrl+shift+t` and `ctrl+g` (to an action with a shell command).
    private let herdrKeymap = Keymap(
        prefix: key("ctrl+b"),
        bindings: [
            .newTab: [.afterPrefix(KeyChord(.character("c"))), .direct(key("ctrl+shift+t"))],
            .toggleSidebar: [.direct(key("ctrl+g"))],
        ]
    )

    private func dispatcher(_ claude: ClaudeKeymap = .defaults, chat: ChatKeymap = .defaults) -> Dispatcher {
        Dispatcher(
            bindings: ShellKeyBindings(keymap: herdrKeymap, policy: .herdrOnly), chat: chat,
            agent: claude.matcher(contexts: chatContexts)
        )
    }

    private func chat(_ bindings: [ChatKeyAction: String]) -> ChatKeymap {
        ChatKeymap(file: ChatKeymapFile(bindings: Dictionary(uniqueKeysWithValues: bindings.map { ($0.rawValue, [$1]) })))
    }

    private func isHerdr(_ outcome: Dispatcher.Outcome) -> Bool {
        if case .herdr = outcome { true } else { false }
    }

    @Test func herdrChordsWinWhereTheConfigBindsThem() {
        var dispatcher = dispatcher()
        // ctrl+g is chat:externalEditor in Claude Code, but the Herdr config binds it.
        let outcome151 = dispatcher.handle(key("ctrl+g"), textInputFocused: true, chatFocused: true)
        #expect(isHerdr(outcome151))
        // The Herdr prefix (ctrl+b) shadows task:background.
        #expect(dispatcher.handle(key("ctrl+b"), textInputFocused: true, chatFocused: true) == .swallowed)
        let outcome548 = dispatcher.handle(KeyChord(.character("c")), textInputFocused: true, chatFocused: true)
        #expect(isHerdr(outcome548))
    }

    @Test func agentBindingsApplyOnlyInAFocusedChat() {
        var dispatcher = dispatcher()
        #expect(dispatcher.handle(key("meta+p"), textInputFocused: true, chatFocused: true)
            == .agent(.modelPicker, sequence: keys("meta+p")))
        #expect(dispatcher.handle(key("meta+p"), textInputFocused: true, chatFocused: false) == .passOn)
        #expect(dispatcher.handle(key("shift+tab"), textInputFocused: false, chatFocused: true)
            == .agent(.cycleMode, sequence: keys("shift+tab")))
        #expect(dispatcher.handle(key("q"), textInputFocused: true, chatFocused: true) == .passOn)
    }

    /// Ctrl+C and Ctrl+D reach the chat under the Herdr defaults and Mac conventions, so the prompt never swallows them;
    /// the chat keymap takes them before the Claude Code `app:interrupt` and `app:exit` bindings.
    @Test func ctrlCAndCtrlDReachTheChatUnderTheHerdrDefaults() {
        var dispatcher = Dispatcher(
            bindings: ShellKeyBindings(keymap: .herdrDefaults), chat: .defaults,
            agent: ClaudeKeymap.defaults.matcher(contexts: chatContexts)
        )
        #expect(dispatcher.handle(key("ctrl+c"), textInputFocused: true, chatFocused: true)
            == .chat(.interrupt, sequence: keys("ctrl+c")))
        #expect(dispatcher.handle(key("ctrl+d"), textInputFocused: true, chatFocused: true)
            == .chat(.exit, sequence: keys("ctrl+d")))
    }

    /// An agent without a keymap (Codex, Antigravity) still gets the chat keys.
    @Test func chatKeysApplyWithoutAnAgentKeymap() {
        var dispatcher = Dispatcher(
            bindings: ShellKeyBindings(keymap: .herdrDefaults), chat: chat([.lineUp: "alt+k", .lineDown: "alt+j"])
        )
        #expect(dispatcher.handle(key("alt+k"), textInputFocused: true, chatFocused: true)
            == .chat(.lineUp, sequence: keys("alt+k")))
        #expect(dispatcher.handle(key("alt+j"), textInputFocused: false, chatFocused: true)
            == .chat(.lineDown, sequence: keys("alt+j")))
        #expect(dispatcher.handle(key("ctrl+c"), textInputFocused: true, chatFocused: true)
            == .chat(.interrupt, sequence: keys("ctrl+c")))
        #expect(dispatcher.handle(key("alt+k"), textInputFocused: true, chatFocused: false) == .passOn)
        #expect(dispatcher.handle(key("alt+l"), textInputFocused: true, chatFocused: true) == .passOn)
    }

    /// Precedence: Herdr, then chat keys, then agent keys; a chat prefix shadows agent sequences that start with it.
    @Test func chatKeysWinOverAgentKeysAndLoseToHerdr() {
        var dispatcher = dispatcher(chat: chat([.lineUp: "meta+p", .top: "ctrl+g", .bottom: "ctrl+x ctrl+z"]))
        #expect(dispatcher.handle(key("meta+p"), textInputFocused: true, chatFocused: true)
            == .chat(.lineUp, sequence: keys("meta+p")))
        #expect(isHerdr(dispatcher.handle(key("ctrl+g"), textInputFocused: true, chatFocused: true)))
        let start = ContinuousClock.now
        #expect(dispatcher.handle(key("ctrl+x"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        // ctrl+x ctrl+s is chat:sendNow in Claude Code; the pending chat sequence takes the press and cancels.
        #expect(dispatcher.handle(key("ctrl+s"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        #expect(dispatcher.handle(key("ctrl+x"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        #expect(dispatcher.handle(key("ctrl+z"), at: start, textInputFocused: true, chatFocused: true)
            == .chat(.bottom, sequence: keys("ctrl+x ctrl+z")))
    }

    /// The key press of Shift+Tab in the prompt, as the window key monitor reads it from `NSEvent`, cycles the mode
    /// with the pressed keys; Herdr names the key `shift+tab`.
    @Test func shiftTabInThePromptCyclesThePermissionMode() throws {
        let chord = try #require(KeyChord(
            keyCode: 48, modifierFlags: KeyChord.EventModifierMask.shift, charactersIgnoringModifiers: "\u{19}"
        ))
        var dispatcher = dispatcher()
        let outcome = dispatcher.handle(chord, textInputFocused: true, chatFocused: true)
        #expect(outcome == .agent(.cycleMode, sequence: keys("shift+tab")))
        guard case let .agent(_, sequence) = outcome else { return }
        #expect(sequence.map(\.description) == ["shift+tab"])
    }

    @Test func scrollBindingsReachTheChatWhileTyping() {
        var dispatcher = dispatcher(chat: chat([.lineUp: "alt+k", .halfPageDown: "alt+shift+j", .halfPageUp: "pageup"]))
        for (press, action) in [("alt+k", ChatKeyAction.lineUp), ("alt+shift+j", .halfPageDown), ("pageup", .halfPageUp)] {
            #expect(dispatcher.handle(key(press), textInputFocused: true, chatFocused: true)
                == .chat(action, sequence: keys(press)), "\(press)")
        }
        // An unbound option chord still types.
        #expect(dispatcher.handle(key("alt+l"), textInputFocused: true, chatFocused: true) == .passOn)
    }

    @Test func commandChordsNeverMatchTheChatOrTheAgent() {
        var dispatcher = dispatcher(
            ClaudeKeymap(json: #"{"bindings": [{"context": "Chat", "bindings": {"cmd+e": "chat:stash"}}]}"#),
            chat: chat([.top: "cmd+up"])
        )
        #expect(dispatcher.handle(key("cmd+e"), textInputFocused: true, chatFocused: true) == .passOn)
        #expect(dispatcher.handle(key("cmd+up"), textInputFocused: true, chatFocused: true) == .passOn)
    }

    @Test func pendingAgentSequenceTakesTheNextPressAndTimesOut() {
        var dispatcher = dispatcher()
        let start = ContinuousClock.now
        #expect(dispatcher.handle(key("ctrl+x"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        // ctrl+shift+t is a Herdr chord, but the pending Claude sequence takes the press first.
        #expect(dispatcher.handle(key("ctrl+s"), at: start + .seconds(1), textInputFocused: true, chatFocused: true)
            == .agent(.sendNow, sequence: keys("ctrl+x ctrl+s")))
        #expect(dispatcher.handle(key("ctrl+x"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        let outcome659 = dispatcher.handle(key("ctrl+shift+t"), at: start + .seconds(4), textInputFocused: true, chatFocused: true)
        #expect(isHerdr(outcome659))
        #expect(dispatcher.handle(key("ctrl+x"), at: start, textInputFocused: true, chatFocused: true) == .swallowed)
        #expect(dispatcher.handle(key("ctrl+q"), at: start + .seconds(1), textInputFocused: true, chatFocused: true) == .swallowed)
    }
}

@Suite struct ReachableSequencesTests {
    private func reachable(_ action: ClaudeKeyAction, _ claude: ClaudeKeymap, _ herdr: ShellKeyBindings) -> [[KeyChord]] {
        Dispatcher.reachableSequences(
            of: action, among: claude.sequences(for: action, in: chatContexts), chat: .defaults,
            agent: claude.matcher(contexts: chatContexts), bindings: herdr
        )
    }

    @Test func dropsSequencesShadowedByHerdrCommandOrEarlierContext() {
        let herdr = ShellKeyBindings(
            keymap: Keymap(prefix: key("ctrl+b"), bindings: [
                .toggleSidebar: [.direct(key("ctrl+g"))], .newTab: [.afterPrefix(KeyChord(.character("c")))],
            ]),
            policy: .herdrOnly
        )
        let claude = ClaudeKeymap(json: #"{"bindings": [{"context": "Chat", "bindings": {"cmd+e": "chat:externalEditor", "ctrl+c": "chat:stash"}}]}"#)
        #expect(reachable(.externalEditor, claude, herdr)
            == [keys("ctrl+x ctrl+e")])
        #expect(reachable(.taskBackground, claude, herdr)
            == [keys("ctrl+x ctrl+b")])
        #expect(reachable(.modelPicker, claude, herdr)
            == [keys("meta+p")])
        // The chat keymap takes ctrl+c.
        #expect(reachable(ClaudeKeyAction(rawValue: "chat:stash"), claude, herdr) == [keys("ctrl+s")])
    }

    @Test func chatSequencesShadowedByHerdrAreDropped() {
        let herdr = ShellKeyBindings(
            keymap: Keymap(prefix: key("ctrl+b"), bindings: [.toggleSidebar: [.direct(key("ctrl+home"))]]),
            policy: .herdrOnly
        )
        let chat = ChatKeymap(file: ChatKeymapFile(bindings: ["scroll:top": ["ctrl+home", "alt+g"]]))
        #expect(Dispatcher.reachableSequences(of: .top, chat: chat, bindings: herdr) == [keys("alt+g")])
        #expect(Dispatcher.reachableSequences(of: .pageUp, chat: chat, bindings: herdr) == [keys("pageup")])
    }
}

@Suite struct RewindTriggerTests {
    @Test func doublePressWithinWindowWhileIdleAndEmpty() {
        var trigger = RewindTrigger()
        let start = ContinuousClock.now
        #expect(trigger.press(at: start, idleWithEmptyDraft: true) == false)
        #expect(trigger.press(at: start + .milliseconds(500), idleWithEmptyDraft: true) == true)
        #expect(trigger.press(at: start + .milliseconds(600), idleWithEmptyDraft: true) == false)
        #expect(trigger.press(at: start + .milliseconds(1500), idleWithEmptyDraft: true) == false)
        #expect(trigger.press(at: start + .milliseconds(1600), idleWithEmptyDraft: false) == false)
        #expect(trigger.press(at: start + .milliseconds(1700), idleWithEmptyDraft: true) == false)
    }
}

@Suite struct ExitKeyPressTests {
    private let start = ContinuousClock.now
    private func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }

    @Test func ctrlCInterruptsWhileWorkingAndClearsADraft() {
        var keys = ExitKeyPress()
        #expect(keys.press(.interrupt, at: at(0), working: true, draftEmpty: true) == .interrupt)
        #expect(keys.press(.interrupt, at: at(100), working: true, draftEmpty: false) == .interrupt)
        #expect(keys.press(.interrupt, at: at(200), working: false, draftEmpty: false) == .clearDraft)
        #expect(keys.hint(at: at(200)) == nil)
    }

    @Test func connectingPressCannotArmArchiveAfterConnection() {
        var keys = ExitKeyPress()
        #expect(keys.press(.interrupt, at: at(0), working: false, draftEmpty: true, canExit: false) == .passOn)
        #expect(keys.hint(at: at(0)) == nil)
        #expect(keys.press(.interrupt, at: at(100), working: false, draftEmpty: true) == .arm)
    }

    @Test func emptyIdlePromptQuitsOnSecondPressWithinWindow() {
        var keys = ExitKeyPress()
        #expect(keys.press(.interrupt, at: at(0), working: false, draftEmpty: true) == .arm)
        #expect(keys.hint(at: at(500)) == .interrupt)
        #expect(keys.hint(at: at(900)) == nil)
        #expect(keys.press(.interrupt, at: at(700), working: false, draftEmpty: true) == .quit)
        #expect(keys.hint(at: at(700)) == nil)
    }

    @Test func ctrlDQuitsOnDoublePressToo() {
        var keys = ExitKeyPress()
        #expect(keys.press(.exit, at: at(0), working: false, draftEmpty: true) == .arm)
        #expect(keys.hint(at: at(0)) == .exit)
        #expect(keys.press(.exit, at: at(300), working: false, draftEmpty: true) == .quit)
    }

    @Test func lateSecondPressArmsAgain() {
        var keys = ExitKeyPress()
        #expect(keys.press(.interrupt, at: at(0), working: false, draftEmpty: true) == .arm)
        #expect(keys.press(.interrupt, at: at(900), working: false, draftEmpty: true) == .arm)
        #expect(keys.press(.interrupt, at: at(1200), working: false, draftEmpty: true) == .quit)
    }

    @Test func otherPressesDisarm() {
        var keys = ExitKeyPress()
        _ = keys.press(.interrupt, at: at(0), working: false, draftEmpty: true)
        #expect(keys.press(.interrupt, at: at(100), working: false, draftEmpty: false) == .clearDraft)
        #expect(keys.press(.interrupt, at: at(200), working: false, draftEmpty: true) == .arm)
        #expect(keys.press(.exit, at: at(300), working: false, draftEmpty: true) == .arm)
        #expect(keys.hint(at: at(300)) == .exit)
        #expect(keys.press(.interrupt, at: at(400), working: false, draftEmpty: true) == .arm)
    }

    @Test func workingWithoutInterruptForwardsTheKey() {
        var keys = ExitKeyPress()
        #expect(keys.press(.interrupt, at: at(0), working: true, canInterrupt: false, draftEmpty: true) == .forward)
        #expect(keys.hint(at: at(0)) == nil)
    }

    @Test func ctrlDDeletesForwardWithADraftAndQuitsEvenWhileWorking() {
        var keys = ExitKeyPress()
        #expect(keys.press(.exit, at: at(0), working: false, draftEmpty: false) == .passOn)
        #expect(keys.press(.exit, at: at(100), working: true, draftEmpty: true) == .arm)
        #expect(keys.press(.exit, at: at(200), working: true, draftEmpty: true) == .quit)
    }
}

@Suite struct PromptHistoryTests {
    @Test func recallsFromEmptyDraftAndStepsBack() {
        var history = PromptHistory(["one", "two", "two", "three"])
        #expect(history.entries == ["one", "two", "three"])
        #expect(history.move(by: -1, draft: "") == "three")
        #expect(history.move(by: -1, draft: "three") == "two")
        #expect(history.move(by: -1, draft: "two") == "one")
        #expect(history.move(by: -1, draft: "one") == nil)
        #expect(history.move(by: 1, draft: "one") == "two")
        #expect(history.move(by: 1, draft: "two") == "three")
        #expect(history.move(by: 1, draft: "three") == "")
        #expect(history.move(by: 1, draft: "") == nil)
    }

    @Test func typedOrEditedDraftLeavesKeysToTheTextView() {
        var history = PromptHistory(["one", "two"])
        #expect(history.move(by: -1, draft: "typed") == nil)
        #expect(history.move(by: -1, draft: "") == "two")
        #expect(history.move(by: -1, draft: "two edited") == nil)
        #expect(history.position == nil)
    }

    @Test func appendedPromptsKeepRecall() {
        var history = PromptHistory(["one", "two"])
        #expect(history.move(by: -1, draft: "") == "two")
        history.update(["one", "two", "three"])
        #expect(history.move(by: -1, draft: "two") == "one")
    }
}

@Suite struct ExternalEditorPlanTests {
    @Test func guiEditorsGetTheirWaitFlag() {
        #expect(ExternalEditorPlan(environment: ["EDITOR": "code"]) == .command(executable: "code", arguments: ["--wait"]))
        #expect(ExternalEditorPlan(environment: ["VISUAL": "/usr/local/bin/subl -w", "EDITOR": "vim"])
            == .command(executable: "/usr/local/bin/subl", arguments: ["-w"]))
        #expect(ExternalEditorPlan(environment: ["EDITOR": "zed --wait"]) == .command(executable: "zed", arguments: ["--wait"]))
    }

    @Test func terminalOrMissingEditorsUseTheDefaultTextEditor() {
        #expect(ExternalEditorPlan(environment: [:]) == .defaultTextEditor)
        #expect(ExternalEditorPlan(environment: ["EDITOR": "nvim"]) == .defaultTextEditor)
        #expect(ExternalEditorPlan(environment: ["VISUAL": " ", "EDITOR": "hx"]) == .defaultTextEditor)
    }
}

@Suite struct RowKeySelectionTests {
    @Test func downEntersAtTopUpOnTopReturnsDownClampsAtBottom() {
        var selection = RowKeySelection<String>()
        let entered = selection.enter(["main", "a", "b"])
        #expect(entered)
        #expect(selection.selected == "main")
        selection.move(by: 1, in: ["main", "a", "b"])
        selection.move(by: 1, in: ["main", "a", "b"])
        selection.move(by: 1, in: ["main", "a", "b"])
        #expect(selection.selected == "b")
        selection.move(by: -1, in: ["main", "a", "b"])
        selection.move(by: -1, in: ["main", "a", "b"])
        #expect(selection.selected == "main")
        selection.move(by: -1, in: ["main", "a", "b"])
        #expect(selection.selected == nil)
        #expect(!selection.isActive)
    }

    @Test func withoutRowsNothingIsSelected() {
        var selection = RowKeySelection<String>()
        let entered = selection.enter([])
        #expect(!entered)
        #expect(selection.selected == nil)
    }

    @Test func vanishedRowCountsAsNoSelection() {
        var selection = RowKeySelection<String>()
        _ = selection.enter(["a", "b"])
        selection.move(by: 1, in: ["a", "b"])
        #expect(selection.selected(in: ["a", "b"]) == "b")
        #expect(selection.selected(in: ["a"]) == nil)
        selection.move(by: 1, in: ["a"])
        #expect(selection.selected == nil)
    }

    @Test func clearReturnsToPrompt() {
        var selection = RowKeySelection<String>()
        _ = selection.enter(["a"])
        selection.clear()
        #expect(selection.selected == nil)
    }
}

@Suite struct ChatKeyConflictTests {
    private let bindings = ShellKeyBindings(
        keymap: Keymap(
            prefix: key("ctrl+b"),
            bindings: [.newTab: [.afterPrefix(KeyChord(.character("c")))], .toggleSidebar: [.direct(key("ctrl+g"))]]
        ),
        policy: .herdrOnly
    )

    private func conflicts(_ text: String, _ action: ChatKeyAction, _ keymap: ChatKeymap = .defaults) -> [ChatKeyConflict] {
        ChatKeyConflict.conflicts(of: keys(text), for: action, in: keymap, bindings: bindings)
    }

    @Test func herdrShortcutAndPrefixTakeTheChord() {
        #expect(conflicts("ctrl+g", .lineUp) == [.herdr(.action(.toggleSidebar))])
        #expect(conflicts("ctrl+b", .lineUp) == [.herdrPrefix])
        #expect(conflicts("ctrl+b ctrl+u", .lineUp) == [.herdrPrefix])
        #expect(conflicts("alt+k", .lineUp).isEmpty)
    }

    @Test func sameSequenceGoesToTheEarlierAction() {
        #expect(conflicts("pageup", .top) == [.chatAction(.pageUp, takesIt: true)])
        var keymap = ChatKeymap.defaults
        keymap.set([keys("ctrl+home")], for: .lineUp)
        #expect(conflicts("ctrl+home", .lineUp, keymap) == [.chatAction(.top, takesIt: false)])
    }

    @Test func longerSequenceShadowsItsPrefix() {
        var keymap = ChatKeymap.defaults
        keymap.set([keys("ctrl+x ctrl+u")], for: .lineUp)
        keymap.set([keys("ctrl+x")], for: .lineDown)
        #expect(conflicts("ctrl+x", .lineDown, keymap) == [.chatAction(.lineUp, takesIt: true)])
        #expect(conflicts("ctrl+x ctrl+u", .lineUp, keymap) == [.chatAction(.lineDown, takesIt: false)])
    }

    @Test func conflictsAgreeWithTheDispatcher() {
        var keymap = ChatKeymap.defaults
        keymap.set([keys("ctrl+g"), keys("alt+k")], for: .lineUp)
        let reachable = WindowKeyDispatcher<String>.reachableSequences(of: .lineUp, chat: keymap, bindings: bindings)
        #expect(reachable == [keys("alt+k")])
        #expect(conflicts("ctrl+g", .lineUp, keymap).contains(.herdr(.action(.toggleSidebar))))
    }
}
