import AgentKit
import Foundation
import HerdrKit
import Testing

struct TranscriptNavigationTests {
    private let left = UUID()
    private let right = UUID()
    private let pane = PaneID(rawValue: "w1:p1")
    private let other = PaneID(rawValue: "w1:p2")
    private let s1 = AgentSessionID(kind: .claude, value: "s1")
    private let s2 = AgentSessionID(kind: .claude, value: "s2")
    private let agents = [
        Subagent(id: "toolu_a", entryID: "e1", agentType: "reviewer", description: "Review", state: .running),
        Subagent(id: "toolu_b", entryID: "e2", description: "Explore", state: .completed),
    ]

    @Test func selectionIsKeptPerSplitAndPane() {
        var navigation = TranscriptNavigation()
        let selection = TranscriptNavigation.Selection(session: s1, subagent: "toolu_a")
        navigation.select(selection, at: .init(split: left, pane: pane))

        #expect(navigation.selection(at: .init(split: left, pane: pane)) == selection)
        #expect(navigation.selection(at: .init(split: right, pane: pane)) == nil)
        // The split shows another pane and returns: the selection of the first pane is still there.
        #expect(navigation.selection(at: .init(split: left, pane: other)) == nil)
        #expect(navigation.selection(at: .init(split: left, pane: pane)) == selection)

        navigation.select(nil, at: .init(split: left, pane: pane))
        #expect(navigation.selection(at: .init(split: left, pane: pane)) == nil)
    }

    @Test func retainDropsClosedSplits() {
        var navigation = TranscriptNavigation()
        let selection = TranscriptNavigation.Selection(session: s1, subagent: "toolu_a")
        navigation.select(selection, at: .init(split: left, pane: pane))
        navigation.select(selection, at: .init(split: right, pane: other))

        navigation.retain(splits: [right])

        #expect(navigation.selection(at: .init(split: left, pane: pane)) == nil)
        #expect(navigation.selection(at: .init(split: right, pane: other)) == selection)
    }

    @Test func resolvesOnlyListedSubagentsOfTheSameSession() {
        let selection = TranscriptNavigation.Selection(session: s1, subagent: "toolu_a")

        #expect(selection.resolve(session: s1, in: agents)?.agentType == "reviewer")
        // The pane switched session (`/clear`, `/resume`).
        #expect(selection.resolve(session: s2, in: agents) == nil)
        #expect(selection.resolve(session: nil, in: agents) == nil)
        // Transcript not loaded yet.
        #expect(selection.resolve(session: s1, in: []) == nil)
    }
}
