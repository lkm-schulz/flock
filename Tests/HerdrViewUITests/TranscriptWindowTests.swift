import AgentKit
import Foundation
@testable import HerdrViewUI
import Testing

struct TranscriptWindowTests {
    private let page = TranscriptWindow.page

    @Test func runningReplyBelongsOnlyToTheActiveTurn() {
        let answer = ConversationItem(id: "a", content: .assistantText("Done"), isFinalAnswer: true)
        let call = ConversationItem(id: "agent", content: .tool(ToolUse(id: "agent", name: "Agent", kind: .subagent(SubagentCall()))))
        let items = [call, answer]
        #expect(ConversationTurns.blocks(items, isWorking: true).runningReplyID == "reply-a")
        #expect(ConversationTurns.blocks(items, isWorking: false).runningReplyID == nil)
        let next = ConversationItem(id: "next", content: .userPrompt(UserPrompt(text: "Continue")))
        #expect(ConversationTurns.blocks(items + [next], isWorking: true).runningReplyID == nil)
    }

    @Test func onlyTheLastAnsweredTurnCanFoldOnCompletion() {
        let prompt = ConversationItem(id: "p", content: .userPrompt(UserPrompt(text: "Go")))
        let step = ConversationItem(id: "s", content: .reasoning(Reasoning(durationMilliseconds: 200)))
        let answer = ConversationItem(id: "a", content: .assistantText("Done"), isFinalAnswer: true)
        let end = ConversationItem(id: "end", content: .turnEnded(TurnEnd()))
        let next = ConversationItem(id: "next", content: .userPrompt(UserPrompt(text: "Continue")))
        let items = [prompt, step, answer]
        #expect(ConversationTurns.blocks(items, isWorking: true).finishingTurnID == nil)
        #expect(ConversationTurns.blocks(items, isWorking: false).finishingTurnID == "turn-after-p")
        #expect(ConversationTurns.blocks(items + [end], isWorking: true).finishingTurnID == "turn-after-p")
        #expect(ConversationTurns.blocks(items + [next], isWorking: true).finishingTurnID == nil)
        #expect(ConversationTurns.blocks([prompt, step], isWorking: false).finishingTurnID == nil)
    }

    @MainActor @Test func savedReplyInheritsStreamingIdentityWithoutReplayingText() {
        let arrivals = ChatArrivals()
        let stream = ConversationItem(id: "stream", content: .assistantText("Done"), isProvisional: true)
        let saved = ConversationItem(id: "saved", content: .assistantText("Done."))
        arrivals.unframedReply = stream.id
        arrivals.willRemove([stream.id], from: [stream])
        arrivals.record([saved][...])
        #expect(arrivals.unframedReply == saved.id)
        #expect(arrivals.continuesReply(["previous", saved.id]))
        #expect(!arrivals.continuesReply(["previous"]))
        #expect(!arrivals.isNew(saved.id))
        arrivals.reset()
        #expect(arrivals.unframedReply == nil)
    }

    @Test func rewindAnimatesOnlyVisibleRemovedRowsNewestFirst() throws {
        let prompt = UserPrompt(text: "Question")
        let items: [ConversationItem] = [
            .init(id: "kept", content: .userPrompt(prompt)),
            .init(id: "target", content: .userPrompt(prompt)),
            .init(id: "work", content: .reasoning(Reasoning())),
            .init(id: "answer", content: .assistantText("Reply")),
            .init(id: "later", content: .userPrompt(prompt)),
        ]
        let effect = RewindEffect(blocks: ConversationTurns.blocks(items, isWorking: false), target: "target")
        let plan = try #require(effect.layout(in: [
            .viewport: CGRect(x: 0, y: 0, width: 400, height: 300),
            .row("kept"): CGRect(x: 0, y: 0, width: 400, height: 30),
            .row("target"): CGRect(x: 0, y: 40, width: 400, height: 30),
            .row("turn-work"): CGRect(x: 0, y: 80, width: 400, height: 30),
            .row("reply-answer"): CGRect(x: 0, y: 120, width: 400, height: 360),
            .bubble("reply-answer"): CGRect(x: 0, y: 120, width: 200, height: 360),
            .row("later"): CGRect(x: 0, y: 490, width: 400, height: 30),
        ], bottomGap: 6))
        let steps = plan.steps
        #expect(!plan.distant)
        #expect(plan.travel == 254)
        var edge = ScrollEdge(offset: 300, contentHeight: 900, containerHeight: 400, insetTop: 32)
        #expect(plan.scrollY(from: edge) == 78)
        edge.offset = 50
        #expect(plan.scrollY(from: edge) == 0)
        #expect(steps.sorted { $0.value.delay < $1.value.delay }.map(\.key) == ["reply-answer", "turn-work", "target"])
        let reply = try #require(steps["reply-answer"])
        #expect(reply.anchor.x == 0.25)
        #expect(reply.anchor.y == 0.25)
    }

    @Test func rewindBeyondWindowBoundsTheStagger() throws {
        let prompt = UserPrompt(text: "Earlier")
        let blocks = (0 ..< 500).map { ConversationBlock.item(.init(id: String($0), content: .userPrompt(prompt))) }
        let effect = RewindEffect(blocks: blocks, target: "1")
        var frames: [RewindFrames.Key: CGRect] = [.viewport: CGRect(x: 0, y: 0, width: 600, height: 600)]
        #expect(effect.layout(in: frames, bottomGap: 6)?.steps.isEmpty == true)
        for i in 0 ..< 12 {
            frames[.row(String(488 + i))] = CGRect(x: 0, y: 50 * i, width: 600, height: 40)
        }
        let plan = try #require(effect.layout(in: frames, bottomGap: 6))
        #expect(plan.distant)
        #expect(plan.travel > 0 && plan.travel <= RewindMotion.maxTravel)
        let steps = plan.steps
        #expect(steps.count == 12)
        #expect(steps["499"]?.delay == 0)
        let last = try #require(steps["488"])
        #expect(last.delay <= RewindMotion.maxStagger)
    }

    private func blocks(_ ids: Range<Int>) -> [ConversationBlock] {
        ids.map { .item(ConversationItem(id: String($0), content: .userPrompt(UserPrompt(text: "Question")))) }
    }

    @Test func showsLastPageByDefaultAndTracksAppends() {
        let window = TranscriptWindow()
        for total in [0, page - 1, page, 500, 501] {
            #expect(window.range(in: blocks(0..<total)) == max(0, total - page)..<total)
        }
    }

    @Test func pagingRetainsOverlapAndEvictsDistantRows() {
        let total = 100_003
        let history = blocks(0..<total)
        let visible = 5
        var window = TranscriptWindow()
        for direction in [TranscriptWindow.Edge.earlier, .later] {
            for _ in 0...total / page {
                let old = window.range(in: history)
                let earlier = direction == .earlier
                if earlier ? old.lowerBound == 0 : old.upperBound == total { break }
                window.shift(direction, in: history, visible: visible)
                let new = window.range(in: history)
                #expect(new.count <= 2 * page + visible)
                if earlier {
                    #expect(new.lowerBound == max(0, old.lowerBound - page))
                    #expect(new.upperBound >= old.lowerBound + visible)
                } else {
                    #expect(new.upperBound == min(total, old.upperBound + page))
                    #expect(new.lowerBound <= old.upperBound - visible)
                }
            }
            let range = window.range(in: history)
            let reached = direction == .earlier ? range.lowerBound == 0 : range.upperBound == total
            #expect(reached)
        }
    }

    @Test func tallViewportCanSpanMultiplePages() {
        var window = TranscriptWindow()
        for _ in 0..<5 {
            let old = window.range(in: blocks(0..<500))
            window.shift(.earlier, in: blocks(0..<500), visible: old.count)
            #expect(window.range(in: blocks(0..<500)) == (old.lowerBound - page)..<500)
        }
        window.shift(.earlier, in: blocks(0..<500), visible: 2)
        #expect(window.range(in: blocks(0..<500)).count == 2 * page + 2)
    }

    @Test func readingSurvivesPrependsAndIncludesPromotedReply() {
        var window = TranscriptWindow()
        window.pin(in: blocks(100..<140))
        let loaded = blocks(0..<141)
        let range = window.range(in: loaded)
        #expect(range == (140 - page)..<141)
        window.reindex(loaded[range])
        #expect(window.range(in: blocks(0..<500)) == (140 - page)..<(140 + page))
        window.shift(.later, in: blocks(0..<500), visible: 3)
        let reading = window.range(in: blocks(0..<500))
        #expect(window.range(in: blocks(0..<550)) == reading)
        #expect(window.range(in: blocks(0..<5)) == 0..<5)
        window.jumpToEnd()
        #expect(window.range(in: blocks(0..<550)) == (550 - page)..<550)
    }

    @Test func startWindowReachingEndCanFollowAgain() {
        var window = TranscriptWindow()
        window.jumpToStart()
        #expect(window.range(in: blocks(0..<500)) == 0..<page)
        window.shift(.later, in: blocks(0..<(2 * page)), visible: 5)
        #expect(window.range(in: blocks(0..<(2 * page))) == 0..<(2 * page))
        window.followEnd()
        #expect(window.range(in: blocks(0..<(2 * page + 1))) == 1..<(2 * page + 1))
    }

    @MainActor @Test func overlapUsesMeasuredHeightsAndCountsMissingRowsConservatively() {
        let heights = TranscriptHeights()
        heights.rows = ["a": 40, "c": 1000]
        let ids = ["a", "b", "c"]
        #expect(heights.covering(100, ids: ids, spacing: 10) == 3)
        #expect(heights.covering(100, ids: ids.reversed(), spacing: 10) == 1)
        #expect(heights.covering(60, ids: ids, spacing: 10) == 2)
    }
}
