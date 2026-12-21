import Foundation

/// Position of one transcript record in the conversation graph of Claude Code.
/// Claude Code appends records and links each to its predecessor (`parentUuid`); a rewind continues from an earlier
/// record, so the file keeps the abandoned branch (docs/research/claude-code.md, Rewind And Branches).
public struct TranscriptNode: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Assistant record; `messageID` is the API message id (`message.id`), shared by the records Claude Code splits
        /// one message into (one per content block).
        case assistant(messageID: String?)
        /// User record holding only `tool_result` blocks.
        case toolResult
        case other
    }

    /// Record `uuid`.
    public var uuid: String
    /// `parentUuid`, or `logicalParentUuid` of a compact boundary (whose `parentUuid` is null); nil for a root.
    public var parent: String?
    public var kind: Kind

    public init(uuid: String, parent: String?, kind: Kind = .other) {
        self.uuid = uuid
        self.parent = parent
        self.kind = kind
    }
}

/// One transcript line: its place in the conversation graph and the records parsed from it.
public struct TranscriptLine: Sendable, Hashable {
    /// Nil for lines outside the conversation graph (`permission-mode`, `ai-title`, ...), which always apply.
    public var node: TranscriptNode?
    public var records: [TranscriptRecord]

    public init(node: TranscriptNode? = nil, records: [TranscriptRecord]) {
        self.node = node
        self.records = records
    }
}

/// The branch of a transcript Claude Code shows, maintained while nodes are appended.
///
/// Active nodes:
/// - The chain: the latest node and its ancestors.
/// - Parallel tool calls: Claude Code writes one assistant record per content block, chained, and attaches each
///   `tool_result` to the record of its call, so all but the last result fork off the chain. An assistant node off the
///   chain is active when it shares its `messageID` with an assistant node on the chain; a tool result node is active
///   when its parent is.
///
/// A node without parent is a root and starts a new chain: Claude Code writes one for the first prompt of a session,
/// and again for the next prompt when the user withdrew that first prompt with Escape, which then leaves the branch
/// (docs/research/claude-code.md, Withdrawn Prompts).
/// A parent counts only when it is a node appended earlier. A node whose parent is unknown or appended later
/// (`logicalParentUuid` of a compact boundary may name a record that is missing or written after the boundary) hangs
/// off the node before it in file order, so history before such a boundary stays.
/// A node whose `uuid` was appended before is ignored (the transcript was re-read).
/// Pure value type; `append` costs time proportional to the appended nodes and the nodes whose state changes.
public struct TranscriptBranch: Sendable, Hashable {
    /// Result of one `append`.
    public struct Update: Sendable, Hashable {
        /// Index of each appended node, in call order; a repeated `uuid` gives the index of the earlier node.
        public var indices: [Int]
        /// Nodes appended before the call whose active state changed, ascending.
        public var changed: [Int]
    }

    private var indexByUUID: [String: Int] = [:]
    private var parents: [Int] = []
    private var kinds: [TranscriptNode.Kind] = []
    private var onChain: [Bool] = []
    private var active: [Bool] = []
    /// Chain indices from the root to the latest node; strictly ascending, since a parent precedes its child.
    private var chain: [Int] = []
    /// Assistant nodes on the chain per message id.
    private var chainMessages: [String: Int] = [:]
    private var assistantsByMessage: [String: [Int]] = [:]
    private var toolResultChildren: [Int: [Int]] = [:]

    public init() {}

    public var count: Int { parents.count }

    public func isActive(_ index: Int) -> Bool { active[index] }

    public func index(of uuid: String) -> Int? { indexByUUID[uuid] }

    public mutating func append(_ nodes: [TranscriptNode]) -> Update {
        let oldCount = count
        var indices: [Int] = []
        for node in nodes {
            if let existing = indexByUUID[node.uuid] {
                indices.append(existing)
                continue
            }
            let index = count
            let parent = node.parent.map { indexByUUID[$0] ?? index - 1 } ?? -1
            indexByUUID[node.uuid] = index
            parents.append(parent)
            kinds.append(node.kind)
            onChain.append(false)
            active.append(false)
            if case let .assistant(id?) = node.kind { assistantsByMessage[id, default: []].append(index) }
            if node.kind == .toolResult, parent >= 0 { toolResultChildren[parent, default: []].append(index) }
            indices.append(index)
        }
        guard count > oldCount else { return Update(indices: indices, changed: []) }

        var touched: [Int] = Array(oldCount..<count)
        var messages: Set<String> = []
        // Walk up from the new latest node to the chain, then cut the chain above the meeting node.
        var path: [Int] = []
        var node = count - 1
        while node >= 0, !onChain[node] {
            path.append(node)
            node = parents[node]
        }
        while let last = chain.last, last > node {
            chain.removeLast()
            setChain(last, false, messages: &messages)
            touched.append(last)
        }
        for node in path.reversed() {
            chain.append(node)
            setChain(node, true, messages: &messages)
            touched.append(node)
        }
        for id in messages { touched += assistantsByMessage[id] ?? [] }

        // A tool result depends on its parent, which has a lower index: ascending order settles each node once its
        // parent settled; children of a changed node join the queue.
        var queue = Array(Set(touched)).sorted()
        var queued = Set(queue)
        var changed: [Int] = []
        var position = 0
        while position < queue.count {
            let node = queue[position]
            position += 1
            let now = shouldBeActive(node)
            guard now != active[node] else { continue }
            active[node] = now
            if node < oldCount { changed.append(node) }
            for child in toolResultChildren[node] ?? [] where queued.insert(child).inserted {
                let at = queue[position...].firstIndex { $0 > child } ?? queue.count
                queue.insert(child, at: at)
            }
        }
        return Update(indices: indices, changed: changed.sorted())
    }

    private mutating func setChain(_ node: Int, _ value: Bool, messages: inout Set<String>) {
        onChain[node] = value
        guard case let .assistant(id?) = kinds[node] else { return }
        let before = chainMessages[id, default: 0]
        let after = before + (value ? 1 : -1)
        chainMessages[id] = after == 0 ? nil : after
        if (before == 0) != (after == 0) { messages.insert(id) }
    }

    private func shouldBeActive(_ node: Int) -> Bool {
        if onChain[node] { return true }
        switch kinds[node] {
        case let .assistant(id?): return chainMessages[id] != nil
        case .toolResult: return parents[node] >= 0 && active[parents[node]]
        case .assistant(nil), .other: return false
        }
    }
}
