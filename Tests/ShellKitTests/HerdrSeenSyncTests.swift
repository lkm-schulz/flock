import HerdrKit
import ShellKit
import Testing
import TestSupport

@Suite struct HerdrSeenSyncTests {
    // Fixture: Herdr focuses w1:p2 (Claude, working); w1:p1 is a shell in another tab.
    private let shell = PaneID(rawValue: "w1:p1")
    private let claude = PaneID(rawValue: "w1:p2")

    private func snapshot(_ status: AgentStatus, of pane: PaneID) -> SessionSnapshot {
        var snapshot = Fixtures.snapshot
        snapshot.panes = snapshot.panes.map { var p = $0; if p.id == pane { p.agentStatus = status }; return p }
        return snapshot
    }

    @Test func marksDonePaneWhetherHerdrFocusesItOrNot() {
        #expect(HerdrSeenSync.paneToMarkSeen(shell, in: snapshot(.done, of: shell), enabled: true) == shell)
        #expect(HerdrSeenSync.paneToMarkSeen(claude, in: snapshot(.done, of: claude), enabled: true) == claude)
    }

    @Test func skipsPaneThatIsNotDone() {
        #expect(HerdrSeenSync.paneToMarkSeen(shell, in: Fixtures.snapshot, enabled: true) == nil)
        #expect(HerdrSeenSync.paneToMarkSeen(claude, in: Fixtures.snapshot, enabled: true) == nil)
        #expect(HerdrSeenSync.paneToMarkSeen(claude, in: snapshot(.idle, of: claude), enabled: true) == nil)
    }

    @Test func sendsNothingWhenDisabledEmptyOrUnknown() {
        #expect(HerdrSeenSync.paneToMarkSeen(shell, in: snapshot(.done, of: shell), enabled: false) == nil)
        #expect(HerdrSeenSync.paneToMarkSeen(nil, in: Fixtures.snapshot, enabled: true) == nil)
        #expect(HerdrSeenSync.paneToMarkSeen(PaneID(rawValue: "w9:p9"), in: Fixtures.snapshot, enabled: true) == nil)
    }
}

@Suite struct SeenDwellTests {
    private let a = PaneID(rawValue: "w1:p1")
    private let b = PaneID(rawValue: "w1:p2")

    private func attended() -> SeenDwell {
        var dwell = SeenDwell(dwell: 5)
        dwell.attention(true, at: 0)
        return dwell
    }

    @Test func dwellMarksPaneOnceAfterFiveSeconds() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 10)
        #expect(dwell.deadline == 15)
        #expect(dwell.advance(to: 14.9) == nil)
        #expect(dwell.advance(to: 15) == a)
        #expect(dwell.deadline == nil)
        #expect(dwell.advance(to: 30) == nil)
    }

    @Test func manualUnreadSurvivesInteractionAndAttentionUntilRevisit() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.markedUnread(a)
        #expect(dwell.interacted(with: a) == nil)
        dwell.attention(false, at: 1)
        dwell.attention(true, at: 2)
        #expect(dwell.advance(to: 10) == nil)
        dwell.show(b, openedByUser: true, at: 11)
        dwell.show(a, openedByUser: true, at: 12)
        #expect(dwell.advance(to: 17) == a)
    }

    @Test func newCompletionReplacesManualUnread() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.markedUnread(a)
        dwell.finished(a, at: 3)
        #expect(dwell.advance(to: 8) == a)
    }

    @Test func changingDelayReschedulesCurrentAndFutureVisits() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.setDelay(12, at: 2)
        #expect(dwell.advance(to: 5) == nil)
        #expect(dwell.advance(to: 14) == a)
        dwell.show(b, openedByUser: true, at: 15)
        #expect(dwell.advance(to: 27) == b)
    }

    @Test func quickSwitchesMarkNothing() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.show(b, openedByUser: true, at: 2)
        dwell.show(a, openedByUser: true, at: 3)
        #expect(dwell.advance(to: 7.9) == nil)
        #expect(dwell.advance(to: 8) == a)
    }

    @Test func reshowingTheShownPaneKeepsTheDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.show(a, openedByUser: true, at: 4)
        #expect(dwell.deadline == 5)
    }

    @Test func interactionMarksAtOnceAndEndsTheDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.interacted(with: a) == a)
        #expect(dwell.deadline == nil)
        #expect(dwell.advance(to: 10) == nil)
        // Every interaction reports the pane; `HerdrSeenSync.paneToMarkSeen` skips panes that are not done.
        #expect(dwell.interacted(with: a) == a)
    }

    @Test func interactionWithAnotherPaneMarksNothing() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.interacted(with: b) == nil)
        #expect(dwell.deadline == 5)
    }

    @Test func lostAttentionRestartsTheDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.attention(false, at: 3)
        #expect(dwell.deadline == nil)
        #expect(dwell.advance(to: 6) == nil)
        dwell.attention(true, at: 10)
        #expect(dwell.deadline == 15)
    }

    @Test func unattendedWindowRunsNoDwell() {
        var dwell = SeenDwell(dwell: 5)
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.deadline == nil)
        #expect(dwell.interacted(with: a) == a)
    }

    @Test func explicitlyOpeningRestoredPaneStartsDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: false, at: 0)
        dwell.show(a, openedByUser: true, at: 10)
        #expect(dwell.advance(to: 14) == nil)
        #expect(dwell.advance(to: 15) == a)
    }

    @Test func panePickedByTheAppRunsNoDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: false, at: 0)
        dwell.attention(false, at: 1)
        dwell.attention(true, at: 2)
        #expect(dwell.deadline == nil)
        #expect(dwell.interacted(with: a) == a)
    }

    @Test func emptySplitRunsNoDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        dwell.show(nil, openedByUser: true, at: 1)
        #expect(dwell.deadline == nil)
        #expect(dwell.advance(to: 10) == nil)
    }

    @Test func seenPaneDwellsAgainWhenShownAnew() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.advance(to: 5) == a)
        dwell.show(b, openedByUser: true, at: 6)
        dwell.show(a, openedByUser: true, at: 7)
        #expect(dwell.deadline == 12)
    }

    @Test func finishWhileShownDwellsAgain() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.advance(to: 5) == a)
        dwell.finished(a, at: 20)
        #expect(dwell.deadline == 25)
        #expect(dwell.advance(to: 25) == a)
    }

    @Test func finishElsewhereOrUnattendedStartsNoDwell() {
        var dwell = attended()
        dwell.show(a, openedByUser: true, at: 0)
        #expect(dwell.advance(to: 5) == a)
        dwell.finished(b, at: 6)
        #expect(dwell.deadline == nil)
        dwell.attention(false, at: 7)
        dwell.finished(a, at: 8)
        #expect(dwell.deadline == nil)
        dwell.attention(true, at: 9)
        #expect(dwell.deadline == 14)
    }
}
