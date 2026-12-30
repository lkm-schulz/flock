import AgentKit
@testable import ClaudeKit
import Foundation
import KeymapKit
import Testing

private func keys(_ text: String) -> [KeyChord] {
    guard let sequence = ClaudeKeymap.parseKeystrokes(text) else { preconditionFailure("bad keystrokes \(text)") }
    return sequence
}

@Suite struct ClaudeKeyRouterTests {
    @Test func nativeSentAndIgnoredActions() {
        #expect(ClaudeKeyRouter.action(.modelPicker) == .openMenu(.model))
        #expect(ClaudeKeyRouter.action(.command("model")) == .openMenu(.model))
        #expect(ClaudeKeyRouter.action(.command("effort")) == .openMenu(.effort))
        #expect(ClaudeKeyRouter.action(.fastMode) == .toggleFastMode)
        #expect(ClaudeKeyRouter.action(.command("fast")) == .toggleFastMode)
        #expect(ClaudeKeyRouter.action(.command("plan")) == .slashCommand("plan"))
        #expect(ClaudeKeyRouter.action(.externalEditor) == .externalEditor)
        #expect(ClaudeKeyRouter.action(.historyPrevious) == .history(offset: -1))
        #expect(ClaudeKeyRouter.action(.historyNext) == .history(offset: 1))
        #expect(ClaudeKeyRouter.action(.cancel) == .cancel)
        // Chat actions of the app (`ChatKeymap`).
        #expect(ClaudeKeyRouter.action(.interrupt) == nil)
        #expect(ClaudeKeyRouter.action(.exit) == nil)
        #expect(ClaudeKeyRouter.action(ClaudeKeyAction(rawValue: "scroll:lineUp")) == nil)
        // Send now is a chat action of the app too; its Claude Code bindings route to the chat send now.
        #expect(ClaudeKeyRouter.action(.sendNow) == .sendNow)
        #expect(ClaudeKeyRouter.action(.cycleMode) == .cycleMode)
        #expect(ClaudeKeyRouter.action(.taskBackground) == .sendKeys)
        #expect(ClaudeKeyRouter.action(.thinkingToggle) == .sendKeys)
        #expect(ClaudeKeyRouter.action(.killAgents) == .sendKeys)
        #expect(ClaudeKeyRouter.action(.queueSubmit) == .queueSubmit)
        #expect(ClaudeKeyRouter.action(.submit) == nil)
        #expect(ClaudeKeyRouter.action(.toggleTranscript) == nil)
        #expect(ClaudeKeyRouter.action(.command("")) == nil)
    }
}

@Suite struct ClaudeAgentKeymapTests {
    private let user = ClaudeKeymap(json: #"""
    {"bindings": [
      {"context": "Global", "bindings": {"ctrl+y": "chat:modelPicker", "meta+u": "command:review"}},
      {"context": "Chat", "bindings": {"ctrl+y": "chat:stash", "meta+e": "command:effort", "meta+r": "command:review"}},
      {"context": "Settings", "bindings": {"meta+q": "command:quit"}}
    ]}
    """#)

    private func press(_ sequence: [KeyChord], _ matcher: inout ChordSequenceMatcher<some Hashable & Sendable>) -> AnyHashable? {
        let start = ContinuousClock.now
        var last: AnyHashable?
        for chord in sequence {
            if case let .matched(target, _) = matcher.handle(chord, at: start) { last = AnyHashable(target) }
        }
        matcher.reset()
        return last
    }

    /// The neutral matcher reaches the same action name as the Claude Code matcher over the chat contexts, so a
    /// sequence shadowed by an earlier context stays shadowed.
    @Test func routingMatchesTheClaudeMatcher() {
        for keymap in [ClaudeKeymap.defaults, user] {
            let agent = AgentKeymap(claude: keymap)
            var neutral = agent.matcher()
            var claude = keymap.matcher(contexts: ClaudeKeyRouter.chatContexts)
            for binding in keymap.bindings {
                let expected = press(binding.sequence, &claude).flatMap { $0.base as? ClaudeKeyAction }?.rawValue
                #expect(press(binding.sequence, &neutral) == expected.map(AnyHashable.init), "\(binding.sequence)")
            }
        }
        let agent = AgentKeymap(claude: user)
        var neutral = agent.matcher()
        #expect(press(keys("ctrl+y"), &neutral) == AnyHashable("chat:stash"))
    }

    @Test func bindingsKeepEveryContextAndMarkActiveOnes() {
        let agent = AgentKeymap(claude: user)
        #expect(agent.bindings.count == user.bindings.count)
        let quit = agent.bindings.first { $0.name == "command:quit" }
        #expect(quit?.isActive == false)
        #expect(quit?.context == "Settings")
        #expect(agent.routing.allSatisfy { $0.isActive })
        #expect(agent.sequences(named: "command:review") == [keys("meta+r"), keys("meta+u")])
    }

    @Test func menuListsClaudeActionsThenUserCommandsWithoutEffort() {
        let agent = AgentKeymap(claude: user)
        #expect(agent.menuItems.map(\.title) == [
            "Toggle Fast Mode", "Cycle Permission Mode", "Toggle Thinking", "Edit Prompt in External Editor",
            "Move Task to Background", "Stop Background Agents", "/review", "/quit",
        ])
        #expect(agent.sendNowSequence == keys("ctrl+enter"))
        #expect(agent.settingShortcuts[.model] == "chat:modelPicker")
        #expect(agent.settingShortcuts[.effort] == "command:effort")
        #expect(agent.chordTimeout == ClaudeKeymap.chordTimeout)
    }
}
