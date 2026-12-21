import AgentKit
import Foundation
@testable import HerdrViewUI
import Testing

@MainActor
struct ChatFindTests {
    private let items: [ConversationItem] = [
        .init(id: "a", content: .userPrompt(.init(text: "😀 src/foo.swift Foo.swift"))),
        .init(id: "b", content: .assistantText("FOO.swift"), isProvisional: true),
    ]

    @Test func hiddenMarkdownTargetsRevealTheSourceOnlyWhenNeeded() {
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        let source = "[Docs](https://example.com) then example"
        let segments = MarkdownSegmentCache.segments(for: source, style: style)
        #expect(FindHighlight(query: "example", active: 1).requiresSource(source, segments: segments))
        #expect(!FindHighlight(query: "Docs", active: 0).requiresSource(source, segments: segments))
    }

    @Test func occurrencesWrapInBothDirections() async {
        let find = ChatFind()
        find.open()
        find.query = "oo.sw"
        await find.refresh(items)
        #expect(find.matches.count == 3)
        find.previous()
        #expect(find.selected?.itemID == "b")
        find.next()
        find.next()
        #expect(find.selected == .init(itemID: "a", occurrence: 1))
        find.query = "absent"
        await find.refresh(items)
        find.next()
        #expect(find.selected == nil)
    }

    @Test func reopeningFindDoesNotNavigateToThePreviousResult() async {
        let find = ChatFind()
        find.jump(query: "foo", itemID: "a")
        await find.refresh(items)
        #expect(find.selected?.itemID == "a")
        find.close()
        find.open()
        await find.refresh(items)
        #expect(find.selected == nil)
    }

    @Test func pendingJumpSurvivesPartialHistoryAndRewind() async {
        let find = ChatFind()
        find.jump(query: "foo", itemID: "b")
        await find.refresh([items[0]])
        await find.refresh(items)
        #expect(find.selected?.itemID == "b")
        await find.refresh([items[0]])
        #expect(find.selected?.itemID == "a")
        find.close()
        #expect(find.selected == nil)
    }

    @Test func revealsOffscreenMessageWithoutLoadingEntireHistory() {
        let blocks = (0..<100).map { ConversationBlock.item(.init(id: String($0), content: .assistantText("reply"))) }
        var window = TranscriptWindow()
        window.reveal(24, in: blocks)
        #expect(window.range(in: blocks).contains(24))
        #expect(window.range(in: blocks).count == TranscriptWindow.page)
        window.reveal(0, in: blocks)
        #expect(window.range(in: blocks).contains(0))
    }
}
