import AgentKit
import SwiftUI

/// Only the live end tracks appends. A pinned window follows the first retained block across history loads.
struct TranscriptWindow: Equatable {
    enum Edge { case earlier, later }

    static let page = 8

    private var start: Int?
    private var firstID: String?
    private var count: Int = Self.page
    private var reserve = 0

    func range(in blocks: [ConversationBlock]) -> Range<Int> {
        let tail = max(0, blocks.count - count)
        guard let start else { return tail..<blocks.count }
        var lower = start
        if let firstID, !blocks.indices.contains(start) || blocks[start].id != firstID {
            lower = blocks.firstIndex { $0.id == firstID } ?? min(start, tail)
        }
        return lower..<min(blocks.count, lower + count + reserve)
    }

    /// After a prepend, cache the new index so streaming updates can use the constant-time lookup again.
    mutating func reindex(_ visible: ArraySlice<ConversationBlock>) {
        guard let first = visible.first, firstID != nil, start != visible.startIndex else { return }
        start = visible.startIndex
        firstID = first.id
    }

    /// A provisional reply lives outside the blocks. Reserve space for completion so the reader
    /// can stay inside the reply as the agent promotes the text into transcript history.
    mutating func pin(in blocks: [ConversationBlock]) {
        guard start == nil, !blocks.isEmpty else { return }
        let lower = range(in: blocks).lowerBound
        start = lower
        firstID = blocks[lower].id
        reserve = Self.page
    }

    mutating func followEnd() {
        start = nil
        firstID = nil
        reserve = 0
    }

    /// Keep the rows covering the viewport at the crossed edge plus one buffer page.
    /// A tall window can require several pages of short rows.
    mutating func shift(_ edge: Edge, in blocks: [ConversationBlock], visible: Int) {
        let old = range(in: blocks)
        let keep = min(old.count, visible + Self.page)
        let lower: Int
        switch edge {
        case .earlier:
            guard old.lowerBound > 0 else { return }
            lower = max(0, old.lowerBound - Self.page)
            count = old.lowerBound - lower + keep
        case .later:
            guard old.upperBound < blocks.count else { return }
            count = min(Self.page, blocks.count - old.upperBound) + keep
            lower = old.upperBound - keep
        }
        start = lower
        firstID = blocks[lower].id
        reserve = lower + count == blocks.count ? Self.page : 0
    }

    mutating func reveal(_ index: Int, in blocks: [ConversationBlock]) {
        guard !range(in: blocks).contains(index) else { return }
        let lower = max(0, min(index - Self.page / 2, blocks.count - Self.page))
        start = lower
        firstID = blocks[lower].id
        count = Self.page
        reserve = 0
    }

    mutating func jumpToStart() {
        self = Self()
        start = 0
    }

    mutating func jumpToEnd() {
        self = Self()
    }
}

/// Heights are local to mounted rows. Until layout reports a height, only spacing is guaranteed.
@MainActor
final class TranscriptHeights {
    var rows: [String: CGFloat] = [:]

    func covering(_ height: CGFloat, ids: some Sequence<String>, spacing: CGFloat) -> Int {
        var remaining = height
        var count = 0
        for id in ids {
            count += 1
            remaining -= rows[id, default: 0] + spacing
            if remaining <= 0 { break }
        }
        return count
    }
}

struct TranscriptWindowEdge: View {
    let edge: TranscriptWindow.Edge
    let jumpToStart: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            if edge == .earlier {
                Button("Go to Start", systemImage: "arrow.up.to.line", action: jumpToStart)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}
