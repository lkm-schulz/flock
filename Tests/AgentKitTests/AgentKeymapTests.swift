import AgentKit
import KeymapKit
import Testing

@Suite struct AgentKeymapTests {
    private let keymap = AgentKeymap(
        bindings: [
            AgentKeyBinding(context: "Chat", sequence: [], name: "mode", action: .cycleMode, isActive: true),
            AgentKeyBinding(context: "Chat", sequence: [], name: "send", action: .sendKeys, isActive: true),
            AgentKeyBinding(context: "Chat", sequence: [], name: "plan", action: .slashCommand("plan"), isActive: true),
            AgentKeyBinding(context: "Chat", sequence: [], name: "top", action: .scroll(.top), isActive: true),
            AgentKeyBinding(context: "Chat", sequence: [], name: "stash", action: nil, isActive: true),
        ]
    )

    @Test func gatePassesActionsTheSessionSupports() {
        let all: AgentCapabilities = [.cycleMode, .terminalKeys, .slashCommands]
        #expect(keymap.action(named: "mode", capabilities: all) == .cycleMode)
        #expect(keymap.action(named: "send", capabilities: all) == .sendKeys)
        #expect(keymap.action(named: "plan", capabilities: all) == .slashCommand("plan"))
    }

    @Test func gateDropsActionsMissingACapability() {
        #expect(keymap.action(named: "mode", capabilities: [.terminalKeys, .slashCommands]) == nil)
        #expect(keymap.action(named: "send", capabilities: [.cycleMode, .slashCommands]) == nil)
        #expect(keymap.action(named: "plan", capabilities: [.cycleMode, .terminalKeys]) == nil)
        #expect(keymap.action(named: "top", capabilities: []) == .scroll(.top))
    }

    @Test func gateDropsUnknownNamesAndBindingsWithoutAction() {
        #expect(keymap.action(named: "stash", capabilities: [.cycleMode]) == nil)
        #expect(keymap.action(named: "missing", capabilities: [.cycleMode]) == nil)
    }
}
