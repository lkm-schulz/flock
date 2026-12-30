import AgentKit
import Foundation
@testable import HerdrViewUI
import SwiftUI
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

    @Test func diagramsKeepTheRenderedTextAndSplitTheMatches() {
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        let source = "Stage 1\n\n| Stage 2 | b |\n| --- | --- |\n| c | Stage 3 |\n\n```mermaid\ngraph LR\n A --> B\n```\n\nStage 4, Stage 5"
        let segments = MarkdownSegmentCache.segments(for: source, style: style)
        #expect(segments.count == 3)
        let find = FindHighlight(query: "stage", active: 3)
        #expect(!find.requiresSource(source, segments: segments))
        #expect(find.split(over: segments).map(\.active) == [nil, nil, 0])
        #expect(FindHighlight(query: "stage", active: 2).split(over: segments).map(\.active) == [2, nil, nil])
        // Only the hidden diagram source contains the match.
        #expect(FindHighlight(query: "graph", active: 0).requiresSource(source, segments: segments))
    }

    @Test func searchTextHoldsOnlyWhatRenderingShows() {
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        let source = "**Sta**ge [Docs](https://example.com)\n\n| cell | b |\n| --- | --- |\n| c | d |\n\n```mermaid\ngraph LR\n```\n\nend"
        let text = TextKitMarkdownRenderer().searchText(source, style: style)
        for shown in ["Stage Docs", "cell", "end"] { #expect(text.contains(shown)) }
        for hidden in ["**", "example.com", "graph", "---"] { #expect(!text.contains(hidden)) }
        var find = FindHighlight(query: "Stage", active: 0)
        let segments = MarkdownSegmentCache.segments(for: source, style: style)
        #expect(find.requiresSource(source, segments: segments))
        find.searchesSource = false
        #expect(!find.requiresSource(source, segments: segments))
    }

    @Test func findStepsKeepTheTablesOfTheMessage() throws {
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        let segments = MarkdownSegmentCache.segments(for: "one\n\n| one | b |\n| --- | --- |\n| c | d |\n\none", style: style)
        guard case let .text(content) = try #require(segments.first) else { return #expect(Bool(false), "no text segment") }
        let palette = MarkdownPalette(environment: EnvironmentValues())
        let view = MarkdownNSTextView()
        view.show(content, palette: palette)
        let table = try #require(view.subviews.first { $0 is MarkdownTableView })
        for active in 0 ..< 3 {
            view.show(content, palette: palette, highlight: FindHighlight(query: "one", active: active))
        }
        view.show(content, palette: palette)
        #expect(view.subviews.contains { $0 === table })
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
