import AppKit
import PerfKit
import SwiftUI

/// `MarkdownRenderer` on Foundation's Markdown parser and TextKit 2: the flowing text of a message (paragraphs, headings,
/// lists, block quotes, code blocks, tables) is one selectable `NSTextView`, so a selection spans the message up to the
/// next separate block. Display math (SwiftMath) and Mermaid diagrams stay separate views.
///
/// Rendering is synchronous: a row has its final height in its first layout pass, which keeps lazy lists stable.
/// Segments and their measured sizes are cached by source, so rows recreated while scrolling skip parsing, building
/// and measuring; text views of rows scrolled away are reused.
public struct TextKitMarkdownRenderer: MarkdownRenderer {
    public init() {}

    public func render(_ markdown: String, style: MarkdownStyle) -> AnyView {
        AnyView(TextKitMarkdownView(markdown: markdown, style: style))
    }

    public func searchText(_ markdown: String, style: MarkdownStyle) -> String {
        MarkdownSegmentCache.segments(for: markdown, style: style).compactMap { segment in
            if case let .text(content) = segment { content.searchText } else { nil }
        }.joined(separator: "\n")
    }

    /// One view per `MarkdownStreamChunks` chunk: chunks before the last keep their source, so their views skip
    /// parsing and layout, and a delta renders only the last chunk.
    public func renderStreaming(_ markdown: String, style: MarkdownStyle) -> AnyView {
        let chunks = MarkdownStreamChunks.chunks(markdown)
        return AnyView(
            VStack(alignment: .leading, spacing: MarkdownSegmentBuilder.blockSpacing(style)) {
                ForEach(chunks.indices, id: \.self) { index in
                    TextKitMarkdownView(markdown: String(chunks[index]), style: style)
                }
            }
            .environment(\.streamingMarkdown, true)
        )
    }
}

struct TextKitMarkdownView: View {
    @Environment(\.findHighlight) private var highlight
    let markdown: String
    let style: MarkdownStyle

    var body: some View {
        let segments = MarkdownSegmentCache.segments(for: markdown, style: style)
        Group {
            // Most messages are one text segment; no stack around it.
            if let highlight, highlight.requiresSource(markdown, segments: segments) {
                FindSourceText(text: markdown, style: style)
            } else if segments.count == 1, case let .text(content) = segments[0] {
                MarkdownTextRepresentable(content: content)
            } else {
                let highlights = highlight?.split(over: segments)
                VStack(alignment: .leading, spacing: MarkdownSegmentBuilder.blockSpacing(style)) {
                    ForEach(segments.indices, id: \.self) { index in
                        SegmentView(segment: segments[index], style: style)
                            .environment(\.findHighlight, highlights?[index])
                    }
                }
            }
        }
    }
}

@MainActor
enum MarkdownSegmentCache {
    private struct Key: Hashable {
        var markdown: String
        var style: MarkdownStyle
    }

    private static var segments: [Key: [MarkdownSegment]] = [:]

    static func segments(for markdown: String, style: MarkdownStyle) -> [MarkdownSegment] {
        let key = Key(markdown: markdown, style: style)
        if let cached = segments[key] {
            Perf.event("markdown.cache.hit", .markdown)
            return cached
        }
        Perf.event("markdown.cache.miss", .markdown)
        let building = Perf.begin("markdown.segments.build", .markdown)
        let built = MarkdownSegmentBuilder.segments(MarkdownDocument(markdown: markdown), style: style)
        Perf.end(building, units: markdown.utf8.count)
        // Bounded; streaming messages add one entry per delta, so the cache is dropped as a whole when full.
        if segments.count > 2000 {
            Perf.event("markdown.cache.evict", .markdown, units: segments.count)
            segments.removeAll()
        }
        segments[key] = built
        return built
    }
}

private struct SegmentView: View {
    let segment: MarkdownSegment
    let style: MarkdownStyle

    var body: some View {
        switch segment {
        case let .text(content):
            MarkdownTextRepresentable(content: content)
        case let .block(block, placement):
            SeparateBlockView(block: block, style: style).placed(placement)
        }
    }
}

private struct SeparateBlockView: View {
    let block: MarkdownBlock
    let style: MarkdownStyle

    var body: some View {
        switch block {
        case let .code("math", source):
            let math = MathImages.render(source, fontSize: style.fontSize * 1.15, display: true)
            let image = Image(nsImage: math.image).renderingMode(.template).foregroundStyle(.primary)
            // A scroll view takes the whole width, so only a formula wider than the message scrolls.
            ViewThatFits(in: .horizontal) {
                image
                ScrollView(.horizontal, showsIndicators: false) { image }
            }
            .padding(.vertical, 2)
        case let .code("mermaid", source):
            MermaidView(source: source) {
                if let code = MarkdownSegmentBuilder.codeText(language: "mermaid", source: source, style: style) {
                    MarkdownTextRepresentable(content: code)
                }
            }
        case .rule:
            Divider().padding(.vertical, 4)
        default:
            // Flowing blocks never reach a separate view.
            EmptyView()
        }
    }
}

private extension View {
    /// Indents a separate block inside lists and quotes and draws the quote bars beside it.
    @ViewBuilder
    func placed(_ placement: MarkdownBlockPlacement) -> some View {
        if placement == MarkdownBlockPlacement() {
            self
        } else {
            let content = padding(.leading, placement.indent)
                .overlay(alignment: .topLeading) {
                    ForEach(placement.quoteBars.indices, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1.5).fill(.quaternary)
                            .frame(width: MarkdownText.quoteBarWidth)
                            .offset(x: placement.quoteBars[index])
                    }
                }
            if placement.secondary { content.markdownSecondary() } else { content }
        }
    }
}
