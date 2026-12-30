import CoreGraphics
import SwiftUI
@testable import HerdrViewUI
import Testing

struct ScrollEdgeTests {
    /// 1000 points of content in a 400 point container under a 50 point toolbar, above a 100 point prompt bar.
    private func edge(offset: CGFloat, content: CGFloat = 1000) -> ScrollEdge {
        ScrollEdge(offset: offset, contentHeight: content, containerHeight: 400, insetTop: 50, insetBottom: 100)
    }

    @Test func bottomIncludesInsetsAndTolerance() {
        #expect(edge(offset: 700).isAtBottom)
        #expect(edge(offset: 700 - ScrollEdge.tolerance).isAtBottom)
        #expect(!edge(offset: 700 - ScrollEdge.tolerance - 1).isAtBottom)
    }

    /// A list rests at its end within `ScrollEdge.endTolerance` (1 pt) of it.
    @Test func endToleranceBoundary() {
        #expect(edge(offset: 700 - ScrollEdge.endTolerance).isAtEnd)
        #expect(!edge(offset: 698).isAtEnd)
        #expect(edge(offset: -50, content: 250).isAtEnd)
    }

    @Test func shortContentFitsOnlyWithBothInsets() {
        #expect(edge(offset: -50, content: 250).fits)
        #expect(edge(offset: -50, content: 250).isAtBottom)
        // Fits the container but not between the bars: scrollable, and at its top far from the bottom.
        #expect(!edge(offset: -50, content: 350).fits)
        #expect(!edge(offset: -50, content: 350).isAtBottom)
    }

    @Test func keyScrollsClampBetweenTopAndBottom() {
        // Visible height between the bars: 250; standard page: 90% of it, 225.
        let steps = KeyScrollSteps.standard
        #expect(edge(offset: 500).offset(after: .lineUp, steps: steps) == 460)
        #expect(edge(offset: 500).offset(after: .halfPageDown, steps: steps) == 612.5)
        #expect(edge(offset: 500).offset(after: .pageUp, steps: steps) == 275)
        #expect(edge(offset: 680).offset(after: .pageDown, steps: steps) == 700)
        #expect(edge(offset: -20).offset(after: .lineUp, steps: steps) == -50)
        #expect(edge(offset: 300).offset(after: .top, steps: steps) == -50)
        #expect(edge(offset: 300).offset(after: .bottom, steps: steps) == 700)
        #expect(edge(offset: -50, content: 250).offset(after: .pageDown, steps: steps) == -50)
    }

    @Test func keyScrollStepsFollowTheSettings() {
        let steps = KeyScrollSteps(line: 60, pageFraction: 0.5)
        #expect(edge(offset: 500).offset(after: .lineDown, steps: steps) == 560)
        #expect(edge(offset: 500).offset(after: .pageUp, steps: steps) == 375)
        #expect(edge(offset: 500).offset(after: .halfPageUp, steps: steps) == 437.5)
    }

    /// A line shorter than the bottom tolerance would leave the bottom without ending following.
    @Test func keyScrollStepsClampToTheirRanges() {
        let steps = KeyScrollSteps(line: 5, pageFraction: 3)
        #expect(edge(offset: 500).offset(after: .lineUp, steps: steps) == 470)
        #expect(edge(offset: 300).offset(after: .pageDown, steps: steps) == 550)
        #expect(KeyScrollSteps.lineRange.lowerBound > ScrollEdge.tolerance)
    }

    /// A page is at least a line, also in a chat whose bars cover the container.
    @Test func pageIsAtLeastALine() {
        let short = ScrollEdge(offset: 500, contentHeight: 1000, containerHeight: 120, insetTop: 50, insetBottom: 100)
        #expect(short.offset(after: .pageUp, steps: .standard) == 460)
    }

    /// `ScrollPosition.scrollTo(y:)` sets content offset y - insetTop (measured on macOS 26). Passing the content
    /// offset unconverted moved a line down by 40 - insetTop: up, under a toolbar taller than a line.
    @Test func keyScrollTargetIsInScrollPositionCoordinates() {
        #expect(edge(offset: 500).scrollPositionY(after: .lineDown, steps: .standard) == 590)
        #expect(edge(offset: 500).scrollPositionY(after: .lineUp, steps: .standard) == 510)
        #expect(edge(offset: 300).scrollPositionY(after: .top, steps: .standard) == 0)
        #expect(edge(offset: 300).scrollPositionY(after: .bottom, steps: .standard) == 750)
    }
}

struct ScrollFollowPolicyTests {
    private func edge(offset: CGFloat, content: CGFloat = 1000, container: CGFloat = 400) -> ScrollEdge {
        ScrollEdge(offset: offset, contentHeight: content, containerHeight: container, insetTop: 50, insetBottom: 100)
    }

    private func step(
        _ isAtBottom: Bool, _ edge: ScrollEdge, from previous: ScrollEdge, userScrolling: Bool = false,
        keyScrollTarget: CGFloat? = nil
    ) -> ScrollFollowPolicy.Step {
        ScrollFollowPolicy.step(
            isAtBottom: isAtBottom, edge: edge, previous: previous, userScrolling: userScrolling,
            keyScrollTarget: keyScrollTarget
        )
    }

    @Test func contentGrowthKeepsFollowing() {
        #expect(step(true, edge(offset: 700, content: 1300), from: edge(offset: 700))
            == .init(isAtBottom: true, scrollToBottom: true))
    }

    /// Content that grew from fitting to past the end by less than the bottom tolerance read as at the bottom, and the
    /// last line of a first show stayed under the bottom bar.
    @Test func growthEndingWithinTheToleranceScrollsToTheEnd() {
        #expect(step(true, edge(offset: 640, content: 950), from: edge(offset: -50, content: 200))
            == .init(isAtBottom: true, scrollToBottom: true))
        #expect(step(true, edge(offset: 649, content: 950), from: edge(offset: -50, content: 200))
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    @Test func growingComposerKeepsTheLastLineVisible() {
        let previous = edge(offset: 700)
        var next = previous
        next.insetBottom += 17
        #expect(step(true, next, from: previous).scrollToBottom)
        #expect(!step(true, next, from: previous, userScrolling: true).scrollToBottom)
        #expect(!step(true, next, from: previous, keyScrollTarget: 690).scrollToBottom)
        next.offset += 17
        #expect(!step(true, next, from: previous).scrollToBottom)
    }

    /// Before the first geometry the previous edge is empty, so the first show counts as growth.
    @Test func firstShowWithinTheToleranceScrollsToTheEnd() {
        let empty = ScrollEdge(offset: 0, contentHeight: 0, containerHeight: 0)
        #expect(step(true, edge(offset: 640, content: 950), from: empty) == .init(isAtBottom: true, scrollToBottom: true))
    }

    /// A key scroll that ends 20 pt above the end stays there: only content growth snaps to the exact end.
    @Test func keyScrollArrivalWithinTheToleranceDoesNotScroll() {
        #expect(step(true, edge(offset: 680), from: edge(offset: 676)) == .init(isAtBottom: true, scrollToBottom: false))
    }

    /// A user scroll released 10 pt above the end stays there when the window resizes later.
    @Test func resizeAfterAUserScrollWithinTheToleranceDoesNotScroll() {
        #expect(step(true, edge(offset: 690, container: 390), from: edge(offset: 690))
            == .init(isAtBottom: true, scrollToBottom: false))
        #expect(step(true, edge(offset: 690, container: 420), from: edge(offset: 690))
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    /// A resize that moves the end beyond the tolerance still scrolls a following list.
    @Test func resizeBeyondTheToleranceScrollsAFollowingList() {
        #expect(step(true, edge(offset: 690, container: 300), from: edge(offset: 690))
            == .init(isAtBottom: true, scrollToBottom: true))
    }

    @Test func userScrollingWithinTheToleranceDoesNotScroll() {
        #expect(step(true, edge(offset: 640, content: 950), from: edge(offset: 640, content: 900), userScrolling: true)
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    @Test func contentGrowthAfterScrollingAwayStaysPut() {
        #expect(step(false, edge(offset: 200, content: 1300), from: edge(offset: 200))
            == .init(isAtBottom: false, scrollToBottom: false))
    }

    @Test func userScrollingLeavesAndReturnsToTheBottom() {
        #expect(step(true, edge(offset: 400), from: edge(offset: 700), userScrolling: true)
            == .init(isAtBottom: false, scrollToBottom: false))
        #expect(step(false, edge(offset: 690), from: edge(offset: 400), userScrolling: true)
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    @Test func geometryAtTheBottomResumesFollowingWithoutUserScrolling() {
        // Content shrank or the window grew, so the end is visible again: the Jump to Latest button hides.
        #expect(step(false, edge(offset: 200, content: 250), from: edge(offset: 200))
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    /// A line up from the bottom animates through offsets within the bottom tolerance; read as at the bottom, the
    /// next frame scrolled back to the bottom.
    @Test func keyScrollInFlightKeepsItsDecision() {
        #expect(step(false, edge(offset: 690), from: edge(offset: 700), keyScrollTarget: 660)
            == .init(isAtBottom: false, scrollToBottom: false))
        #expect(step(false, edge(offset: 690), from: edge(offset: 700), userScrolling: true, keyScrollTarget: 660)
            == .init(isAtBottom: true, scrollToBottom: false))
    }

    /// Measured live: the animation phase of a line up began while the edge was still at the bottom.
    @Test func onlyTheEndOfAUserScrollDecidesByTheEdge() {
        #expect(!ScrollFollowPolicy.isAtBottom(false, edge: edge(offset: 700), userScrollEnded: false))
        #expect(ScrollFollowPolicy.isAtBottom(false, edge: edge(offset: 700), userScrollEnded: true))
        #expect(!ScrollFollowPolicy.isAtBottom(true, edge: edge(offset: 400), userScrollEnded: true))
    }

    @Test func keyScrollEndsOnArrivalOrWhenTheTargetLeavesTheRange() {
        #expect(!edge(offset: 690).keyScrollEnded(at: 660))
        #expect(edge(offset: 660.4).keyScrollEnded(at: 660))
        #expect(edge(offset: 200, content: 500).keyScrollEnded(at: 660))
    }

    @Test func keyScrollEndsFollowingUnlessItReachesTheBottom() {
        #expect(!ScrollFollowPolicy.step(keyScrollTo: 660, edge: edge(offset: 700)).isAtBottom)
        #expect(ScrollFollowPolicy.step(keyScrollTo: 700, edge: edge(offset: 500)).isAtBottom)
    }
}

struct ScrollEdgeGeometryTests {
    /// Geometry reported at the end of a transcript in an 800 pt chat, measured on macOS 27.2.1: the container
    /// excludes the toolbar (52 pt) and the prompt bar (79 pt). Read as the full height, the end sat 131 pt short of
    /// the bottom, so Jump to Latest showed at the end and following scrolled to the end on every geometry change.
    @Test func endOfTranscriptIsTheBottom() {
        let geometry = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 5696), contentSize: CGSize(width: 830, height: 6417),
            contentInsets: EdgeInsets(top: 52, leading: 0, bottom: 79, trailing: 0),
            containerSize: CGSize(width: 830, height: 669)
        )
        let edge = ScrollEdge(geometry)
        #expect(edge.containerHeight == 800)
        #expect(edge.distanceToBottom == 0)
        #expect(edge.isAtBottom)
        #expect(edge.offset(after: .bottom, steps: .standard) == 5696)
    }

    /// Short transcript under `defaultScrollAnchor(.bottom)`: SwiftUI pads the top inset to push the content down.
    @Test func shortTranscriptAnchoredAtTheBottomFits() {
        let geometry = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: -681), contentSize: CGSize(width: 830, height: 40),
            contentInsets: EdgeInsets(top: 681, leading: 0, bottom: 79, trailing: 0),
            containerSize: CGSize(width: 830, height: 669)
        )
        #expect(ScrollEdge(geometry).fits)
        #expect(ScrollEdge(geometry).isAtBottom)
    }
}
