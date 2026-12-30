import AgentKit
@testable import HerdrViewUI
import TestSupport
import Testing

@Suite struct LeftoverShellsTests {
    private func leftover(_ count: Int) -> LeftoverShells {
        LeftoverShells(
            session: FakeAgentSession(), subagent: Subagent(id: "s", entryID: "s", description: "worker", isBackground: true, state: .stopped, changedAt: 0),
            shells: (1 ... count).map { BackgroundShell(id: "\($0)", entryID: "\($0)", title: "command \($0)") }
        )
    }

    @Test func oneCommandReadsInTheSingular() {
        #expect(leftover(1).title == "Stop the running command?")
        #expect(leftover(1).stopLabel == "Stop Command")
        #expect(leftover(1).message.hasSuffix("left this command running:\n\ncommand 1"))
    }

    @Test func longListsEndInACount() {
        #expect(leftover(7).title == "Stop 7 running commands?")
        #expect(leftover(7).message.hasSuffix("command 5\nand 2 more"))
        #expect(leftover(5).message.hasSuffix("command 5"))
    }
}
