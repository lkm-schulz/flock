import AgentKit
import SwiftUI

extension EnvironmentValues {
    @Entry var chatFind: ChatFind?
    @Entry var findHighlight: FindHighlight?
}

struct FindHighlight: Equatable {
    let query: String
    var active: Int?
    /// False: the matches were counted in `MarkdownRenderer.searchText`, so rendering hides none of them.
    var searchesSource = true

    func ranges(in text: String) -> [Range<String.Index>] {
        guard !query.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        while start < text.endIndex,
              let range = text.range(of: query, options: [.caseInsensitive, .literal], range: start..<text.endIndex),
              !range.isEmpty {
            ranges.append(range)
            start = range.upperBound
        }
        return ranges
    }

    func color(_ index: Int) -> NSColor {
        index == active ? .systemOrange.withAlphaComponent(0.8) : .systemYellow.withAlphaComponent(0.4)
    }

    // Find in a chat and the library index use source text. Reveal the source when rendering hides a match.
    @MainActor func requiresSource(_ markdown: String, segments: [MarkdownSegment]) -> Bool {
        guard searchesSource else { return false }
        return segments.reduce(0) { $0 + count(in: $1) } != ranges(in: markdown).count
    }

    /// The highlight of each segment: `active` counts across the message, the text view of a segment from its own start.
    @MainActor func split(over segments: [MarkdownSegment]) -> [FindHighlight] {
        var start = 0
        return segments.map { segment in
            let count = count(in: segment)
            defer { start += count }
            var highlight = self
            highlight.active = active.flatMap { (start ..< start + count).contains($0) ? $0 - start : nil }
            return highlight
        }
    }

    @MainActor private func count(in segment: MarkdownSegment) -> Int {
        guard case let .text(content) = segment else { return 0 }
        return ranges(in: content.searchText).count
    }
}

struct FindSourceText: View {
    let text: String
    let style: MarkdownStyle

    var body: some View { MarkdownTextRepresentable(content: source) }

    private var source: MarkdownTextContent {
        let font = style.fontFamily.flatMap { NSFont(name: $0, size: style.fontSize) } ?? .systemFont(ofSize: style.fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        let source = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
        return MarkdownTextContent(source)
    }
}

@MainActor @Observable
final class ChatFind {
    struct Match: Equatable {
        let itemID: String
        let occurrence: Int
    }

    var allChats: ((String) -> Void)?
    var didClose: (() -> Void)?
    private(set) var isOpen = false
    var barHeight: CGFloat = 0
    private(set) var focusRequest = 0
    private var matchingIDs = Set<String>()
    private(set) var matches: [Match] = [] {
        didSet { matchingIDs = Set(matches.map(\.itemID)) }
    }
    private(set) var index = 0
    private var target: String?
    var query = "" {
        didSet {
            if oldValue != query {
                matches = []
                target = nil
                index = 0
            }
        }
    }

    var selected: Match? { matches.indices.contains(index) ? matches[index] : nil }

    // Only the first block has no preceding scrollable space to clear the floating bar.
    func topSpacing(for first: ConversationBlock?) -> CGFloat {
        guard let selected, first?.containsMessage(selected.itemID) == true else { return 0 }
        return barHeight
    }

    func open() {
        if !isOpen { query = "" }
        isOpen = true
        focusRequest += 1
    }

    func close() {
        isOpen = false
        matches = []
        target = nil
        didClose?()
    }

    func jump(query: String, itemID: String) {
        open()
        self.query = query
        target = itemID
        matches = []
    }

    func next() { move(1) }
    func previous() { move(-1) }

    private func move(_ delta: Int) {
        guard !matches.isEmpty else { return }
        index = (index + delta + matches.count) % matches.count
    }

    func refresh(_ items: [ConversationItem]) async {
        let needle = query
        guard isOpen, !needle.isEmpty else { return }
        let result = await Self.search(items, query: needle)
        guard !Task.isCancelled, isOpen, query == needle else { return }
        let current = selected
        matches = result
        if let target, let found = result.firstIndex(where: { $0.itemID == target }) {
            index = found
            self.target = nil
        } else {
            index = current.flatMap { result.firstIndex(of: $0) } ?? 0
        }
    }

    nonisolated private static func search(_ items: [ConversationItem], query: String) async -> [Match] {
        let highlight = FindHighlight(query: query, active: nil)
        var results: [Match] = []
        for item in items {
            if Task.isCancelled { return [] }
            guard let text = item.searchText else { continue }
            for occurrence in highlight.ranges(in: text).indices {
                results.append(Match(itemID: item.id, occurrence: occurrence))
            }
        }
        return results
    }

    func highlight(_ id: String) -> FindHighlight? {
        guard isOpen, matchingIDs.contains(id) else { return nil }
        return FindHighlight(query: query, active: selected?.itemID == id ? selected?.occurrence : nil)
    }
}

struct ChatFindBar: View {
    @Bindable var find: ChatFind
    let items: [ConversationItem]
    var prompt = "Find in chat"
    private struct Request: Equatable {
        let query: String
        let focus: Int
        let items: [ConversationItem]
    }
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $find.query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { find.next() }
                .onKeyPress(.return, phases: .down) { event in
                    guard event.modifiers == .shift else { return .ignored }
                    find.previous()
                    return .handled
                }
                .onExitCommand { find.close() }
                .task(id: find.focusRequest) { focused = true }
            if !find.query.isEmpty {
                Text(find.matches.isEmpty ? "0 matches" : "\(find.index + 1) of \(find.matches.count)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Group {
                Button("Previous Match", systemImage: "chevron.up", action: find.previous).inlineIconButton()
                Button("Next Match", systemImage: "chevron.down", action: find.next).inlineIconButton()
            }.disabled(find.matches.isEmpty)
            if let allChats = find.allChats {
                Button("Search All Chats", systemImage: "text.magnifyingglass") {
                    find.close()
                    allChats(find.query)
                }.inlineIconButton().help("Search all chats (⇧⌘F)")
            }
            Button("Close Find", systemImage: "xmark", action: find.close).inlineIconButton()
        }
        .task(id: Request(query: find.query, focus: find.focusRequest, items: items)) {
            await find.refresh(items)
        }
        .buttonStyle(.borderless)
        .padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .frame(maxWidth: 440)
        .padding(.horizontal, ChatView.sideMargin)
        .padding(.top, ChatView.sideMargin)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { find.barHeight = $0 }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

extension ConversationBlock {
    func containsMessage(_ id: String) -> Bool {
        switch self {
        case .item(let item): item.id == id
        case .reply(let items): items.contains { $0.id == id }
        case .work(let work): work.steps.contains { $0.id == id }
        case .finishedSubagents: false
        }
    }
}
