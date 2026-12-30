import Foundation

/// Conversation items arranged for reading: each turn folds its work into one `TurnWork`, the closing message of the
/// turn stays visible as a `reply`.
///
/// Contract (pure, total):
/// - A turn is the run of assistant items (text, reasoning, tools, plans) between two boundary items. Boundaries are
///   every other item kind: user prompts, slash commands, command output, notices, compactions, turn ends.
/// - Boundaries appear as `item` blocks in conversation order, except `turnEnded`, which sets the duration of the turn
///   before it.
/// - An interruption (`turnEnded` with outcome `interrupted`, or an `interrupted` notice) marks the `work` block of
///   the turn before it (`TurnWork.isInterrupted`); without a `work` block the interruption is an `item` block.
/// - Subagent calls interrupt tool batches and keep their position among the steps. A collapsed finished
///   turn groups completed agents and lists outstanding agents individually. Without other work the agent
///   rows stand alone.
/// - The closing message of a turn is its final-answer items (`ConversationItem.isFinalAnswer`), in order, when it
///   has any; else, in a finished turn, its trailing assistant text and plan items; a running turn without final
///   answer has none. A turn yields a `work` block with every other item, when any exists, then a `reply` with the
///   closing message, when it has one.
/// - The last turn is running when `isWorking` is true and no `turnEnded` follows it. With `isWorking` and a
///   conversation that ends at a boundary, an empty running `work` block follows, so a just-sent prompt shows the
///   live row.
/// - Block ids are stable while a turn grows: work has the id `turn-<first item id>`, a reply `reply-<first item id>`,
///   a tool batch `batch-<first item id>`.
/// - Provisional items (`ConversationItem.isProvisional`) form no block: `provisionalReplies` lists them for the live
///   reply rows below the last block, so streaming text never folds into the work of its turn.
/// - Assistant text items without visible text form no block and count as no turn content (Codex starts an empty
///   message for the inner turn of a review and never completes it).
/// - A `SettingChange` is an `item` block with an info notice, after the item it followed. It never splits a turn: a
///   change during a turn follows the blocks of the turn. When the item is gone (rewind, ids of a restored history),
///   the position comes from the timestamps, or from the prompt count when the items before it have none; a change
///   older than every item is left out. Changes of one setting without a block between them merge.
public enum ConversationTurns {
    public static func blocks(
        _ items: [ConversationItem], isWorking: Bool, finishedSubagents: Set<String> = [],
        steeredPrompts: Set<String> = [], settingChanges: [SettingChange] = []
    ) -> [ConversationBlock] {
        let items = items.contains(where: { $0.isProvisional || $0.isBlankText })
            ? items.filter { !$0.isProvisional && !$0.isBlankText } : items
        var changes = placed(settingChanges, in: items)[...]
        var blocks: [ConversationBlock] = []
        var turn: [ConversationItem] = []
        var boundaryID: String?
        var replyIndex: Int?

        /// Returns whether a `work` block was added.
        @discardableResult func flush(duration: Int?, running: Bool, interrupted: Bool = false, continued: Bool = false) -> Bool {
            defer { turn = [] }
            guard !turn.isEmpty || running else { return false }
            let calls = turn.filter(\.isSubagentTool)
            let work = turn.filter { !$0.isSubagentTool }
            let folded: [ConversationItem]
            let closing: [ConversationItem]
            if work.contains(where: \.isFinalAnswer) {
                folded = work.filter { !$0.isFinalAnswer }
                closing = work.filter(\.isFinalAnswer)
            } else if running {
                (folded, closing) = (work, [])
            } else {
                let closingStart = work.lastIndex { $0.closingText == nil }.map { $0 + 1 } ?? 0
                (folded, closing) = (Array(work[..<closingStart]), Array(work[closingStart...]))
            }
            let hasWork = running || !folded.isEmpty || (continued && !calls.isEmpty)
            if hasWork {
                let steps: [ConversationItem]
                if calls.isEmpty {
                    steps = folded
                } else {
                    // Determine closing text without subagents first, then preserve the original call order.
                    let replyIDs = Set(closing.map(\.id))
                    steps = turn.filter { !replyIDs.contains($0.id) }
                }
                blocks.append(.work(TurnWork(
                    items: steps, isRunning: running, isInterrupted: interrupted, durationMilliseconds: running ? nil : duration ?? Self.span(turn),
                    hasReply: !closing.isEmpty, continued: continued, id: runningID, expansionID: expansionID,
                    collapsedSubagents: running ? [] : subagentBlocks(calls, finished: finishedSubagents)
                )))
            } else {
                blocks += subagentBlocks(calls, finished: finishedSubagents)
            }
            if !closing.isEmpty {
                replyIndex = blocks.count
                blocks.append(.reply(closing))
            }
            return hasWork
        }
        // The first step changes the transcript block ID. Keep manual expansion tied to the preceding boundary.
        var expansionID: String { "turn-after-\(boundaryID ?? "start")" }
        var runningID: String { turn.first.map { "turn-" + $0.id } ?? expansionID }

        /// Adds the changes that follow an item up to `index`. Called only between turns.
        func showChanges(through index: Int) {
            var shown: [SettingChange] = []
            while let next = changes.first, next.index <= index {
                changes.removeFirst()
                shown.merge(next.change)
            }
            blocks += shown.map { change in
                .item(ConversationItem(
                    id: "setting-" + change.id, timestamp: change.timestamp,
                    content: .notice(Notice(kind: .info, text: change.text))
                ))
            }
        }

        for (index, item) in items.enumerated() {
            if item.isTurnContent {
                turn.append(item)
            } else if case let .turnEnded(end) = item.content {
                // A failed turn carries its own notice.
                let interrupted = end.outcome == .interrupted
                let marked = flush(duration: end.durationMilliseconds, running: false, interrupted: interrupted)
                // Notices can separate the closing reply from the provider's turn end.
                if let usage = end.usage, let replyIndex, case .reply(var reply) = blocks[replyIndex] {
                    reply[reply.count - 1].usage = usage
                    blocks[replyIndex] = .reply(reply)
                }
                replyIndex = nil
                if interrupted, !marked { blocks.append(.item(item)) }
                boundaryID = item.id
                showChanges(through: index)
            } else {
                let interrupted = if case let .notice(notice) = item.content { notice.kind == .interrupted } else { false }
                let marked = flush(
                    duration: nil, running: false, interrupted: interrupted,
                    continued: isWorking && steeredPrompts.contains(item.id)
                )
                switch item.content {
                case .userPrompt, .slashCommand, .commandOutput: replyIndex = nil
                default: break
                }
                // The mark of an interrupted turn belongs to the turn, so changes follow it.
                if !interrupted { showChanges(through: index - 1) }
                if !interrupted || !marked { blocks.append(.item(item)) }
                boundaryID = item.id
                showChanges(through: index)
            }
        }
        // After a turn end or another boundary, `turn` is empty: the work belongs to a turn not yet recorded.
        flush(duration: nil, running: isWorking)
        showChanges(through: items.count)
        return blocks
    }

    /// Index of the item each change follows, in item order.
    private static func placed(
        _ changes: [SettingChange], in items: [ConversationItem]
    ) -> [(index: Int, change: SettingChange)] {
        guard !changes.isEmpty, !items.isEmpty else { return [] }
        let anchors = Set(changes.map(\.afterItemID))
        var indices: [String: Int] = [:]
        for (index, item) in items.enumerated() where anchors.contains(item.id) { indices[item.id] = index }
        return changes.compactMap { change in
            guard let index = indices[change.afterItemID] ?? index(of: change, in: items) else { return nil }
            // The first item of the turn may arrive after the change.
            let startsTurn = change.duringTurn && !items[index].isTurnContent
                && (index + 1 == items.count || items[index + 1].isTurnContent)
            return (startsTurn ? index + 1 : index, change)
        }
        .sorted { ($0.index, $0.change.timestamp) < ($1.index, $1.change.timestamp) }
    }

    /// Index of the item before `change` in a history without the item it followed; nil when every item is later.
    private static func index(of change: SettingChange, in items: [ConversationItem]) -> Int? {
        let later = items.firstIndex { item in item.timestamp.map { $0 > change.timestamp } ?? false }
        let earlier = items[..<(later ?? items.count)]
        guard !earlier.isEmpty else { return nil }
        if earlier.contains(where: { $0.timestamp != nil }) { return earlier.count - 1 }
        let prompts = earlier.indices.filter { if case .userPrompt = items[$0].content { true } else { false } }
        let end = change.promptCount < prompts.count ? prompts[change.promptCount] : earlier.count
        return end > 0 ? end - 1 : nil
    }

    private static func subagentBlocks(_ calls: [ConversationItem], finished: Set<String>) -> [ConversationBlock] {
        guard let first = calls.first else { return [] }
        let done = calls.filter { finished.contains($0.id) }
        let group = done.isEmpty ? [] : [ConversationBlock.finishedSubagents(done, id: "agents-" + first.id)]
        return group + calls.filter { !finished.contains($0.id) }.map(ConversationBlock.item)
    }

    /// Provisional assistant texts in conversation order: the live reply rows below the blocks.
    public static func provisionalReplies(_ items: [ConversationItem]) -> [ConversationItem] {
        // Not only trailing ones: an item of another stream (a subagent event) may land after text still streaming.
        items.filter { item in
            guard item.isProvisional, case .assistantText = item.content else { return false }
            return true
        }
    }

    /// Milliseconds between the first and last timestamp; nil without two timestamps.
    static func span(_ items: [ConversationItem]) -> Int? {
        let times = items.compactMap(\.timestamp)
        guard let first = times.min(), let last = times.max(), last > first else { return nil }
        return Int(last.timeIntervalSince(first) * 1000)
    }
}

/// One item of `ConversationTurns.blocks`.
public enum ConversationBlock: Identifiable, Sendable, Hashable {
    /// Item shown on its own: user prompt, slash command, command output, notice, compaction, interrupted turn end,
    /// subagent tool.
    case item(ConversationItem)
    /// Work of one turn, shown folded.
    case work(TurnWork)
    /// Closing message of a finished turn: consecutive assistant text and plan items, never empty.
    case reply([ConversationItem])
    /// Finished subagent tools of one turn, shown as one compact row; never empty.
    case finishedSubagents([ConversationItem], id: String)

    public var id: String {
        switch self {
        case let .item(item): item.id
        case let .work(work): work.id
        case let .reply(items): "reply-" + (items.first?.id ?? "")
        case let .finishedSubagents(_, id): id
        }
    }
}

/// Tools, reasoning and working notes of one turn.
public struct TurnWork: Sendable, Hashable, Identifiable {
    public let id: String
    public let expansionID: String
    public let steps: [WorkStep]
    public let collapsedSubagents: [ConversationBlock]
    public let isRunning: Bool
    /// The user stopped the turn.
    public let isInterrupted: Bool
    /// Duration of a finished turn: the `turnEnded` item, else the timestamp span; nil when unknown or running.
    public let durationMilliseconds: Int?
    /// A `reply` block of the turn follows; in a running turn, once a final answer arrived.
    public let hasReply: Bool
    /// Earlier steps of a turn that continues below a Send Now prompt.
    public let continued: Bool

    public init(
        items: [ConversationItem], isRunning: Bool, isInterrupted: Bool = false, durationMilliseconds: Int?,
        hasReply: Bool = false, continued: Bool = false, id: String? = nil, expansionID: String? = nil, collapsedSubagents: [ConversationBlock] = []
    ) {
        self.id = id ?? "turn-" + (items.first?.id ?? "")
        self.expansionID = expansionID ?? self.id
        steps = WorkStep.steps(items)
        self.isRunning = isRunning
        self.isInterrupted = isInterrupted
        self.durationMilliseconds = durationMilliseconds
        self.hasReply = hasReply
        self.continued = continued
        self.collapsedSubagents = collapsedSubagents
    }

    public var tools: [ToolUse] { steps.flatMap { $0.batch?.tools ?? [] } }
    public var reasoningMilliseconds: Int { steps.reduce(0) { $0 + ($1.batch?.reasoningMilliseconds ?? 0) } }
    public var reasoningCount: Int { steps.reduce(0) { $0 + ($1.batch?.reasoningCount ?? 0) } }
    public var notes: [String] { steps.compactMap { if case let .note(_, text) = $0 { text } else { nil } } }

    /// Only preview notes after the last spawn so replacing the preview never moves an agent card.
    public var latestNoteAfterSpawn: WorkStep? {
        for step in steps.reversed() {
            switch step {
            case .note: return step
            case .subagent: return nil
            case .tools: continue
            }
        }
        return nil
    }

    public var subagentCalls: [ConversationItem] {
        steps.compactMap { if case let .subagent(item) = $0 { return item } else { return nil } }
    }

    /// Tool in progress, else the latest tool.
    public var currentTool: ToolUse? { tools.last(where: \.isRunning) ?? tools.last }

    /// Tertiary part of the fold row: `2 reads · 7 commands · thought 9s · 2 notes`.
    public var summary: String {
        var parts = ToolCounts(tools).phrases
        if reasoningCount > 0 {
            parts.append(reasoningMilliseconds >= 1000 ? "thought \(DurationText.compact(reasoningMilliseconds))" : "thought")
        }
        if !notes.isEmpty { parts.append(plural(notes.count, "note", "notes")) }
        return parts.joined(separator: " · ")
    }

    /// Primary part of the fold row: `Worked for 33s`, `Interrupted after 33s`, or `Working · 3 commands` while running.
    public var title: String {
        if isRunning {
            let counts = ToolCounts(tools).phrases
            return counts.isEmpty ? "Working" : "Working · " + counts.joined(separator: ", ")
        }
        let duration = durationMilliseconds.map { DurationText.compact(max(1000, $0)) }
        if isInterrupted { return duration.map { "Interrupted after \($0)" } ?? "Interrupted" }
        return duration.map { "Worked for \($0)" } ?? "Worked"
    }
}

/// One line of expanded `TurnWork`.
public enum WorkStep: Sendable, Hashable, Identifiable {
    /// Consecutive tools with the reasoning between them.
    case tools(ToolBatch)
    case subagent(ConversationItem)
    /// Assistant text or plan that is not the closing message; `id` is the item id.
    case note(id: String, text: String)

    public var id: String {
        switch self {
        case let .tools(batch): batch.id
        case let .subagent(item): item.id
        case let .note(id, _): id
        }
    }

    var batch: ToolBatch? { if case let .tools(batch) = self { batch } else { nil } }

    static func steps(_ items: [ConversationItem]) -> [WorkStep] {
        var steps: [WorkStep] = []
        var batch: ToolBatch?
        func close() {
            if let batch { steps.append(.tools(batch)) }
            batch = nil
        }
        for item in items {
            switch item.content {
            case .tool where item.isSubagentTool:
                close()
                steps.append(.subagent(item))
            case let .tool(tool):
                if batch == nil { batch = ToolBatch(id: "batch-" + item.id) }
                batch?.tools.append(tool)
            case let .reasoning(reasoning):
                if batch == nil { batch = ToolBatch(id: "batch-" + item.id) }
                batch?.reasoningCount += 1
                batch?.reasoningMilliseconds += reasoning.durationMilliseconds ?? 0
            case let .assistantText(text), let .plan(text):
                close()
                steps.append(.note(id: item.id, text: text))
            default:
                break
            }
        }
        close()
        return steps
    }
}

/// Consecutive tools, summarized: `Ran swift build, git status, +2` for commands alone, `Edited Model.swift` for edits
/// alone, `Explored Model.swift, Parser.swift · 2 searches · 1 command` otherwise.
public struct ToolBatch: Sendable, Hashable, Identifiable {
    public let id: String
    public var tools: [ToolUse] = []
    public var reasoningCount = 0
    public var reasoningMilliseconds = 0
    /// Names a batch line lists before `+N`.
    public static let listedNames = 3

    public init(id: String, tools: [ToolUse] = [], reasoningCount: Int = 0, reasoningMilliseconds: Int = 0) {
        self.id = id
        self.tools = tools
        self.reasoningCount = reasoningCount
        self.reasoningMilliseconds = reasoningMilliseconds
    }

    public var isRunning: Bool { tools.contains(where: \.isRunning) }
    public var hasFailure: Bool { tools.contains(where: \.hasFailed) }

    public var verb: String {
        if tools.isEmpty { return "Thought" }
        if tools.allSatisfy(\.kind.isCommand) { return isRunning ? "Running" : "Ran" }
        if tools.allSatisfy(\.kind.isEdit) { return isRunning ? "Editing" : "Edited" }
        return isRunning ? "Exploring" : "Explored"
    }

    /// Text after the verb.
    public var detail: String {
        if tools.isEmpty {
            return reasoningMilliseconds >= 1000 ? "for \(DurationText.compact(reasoningMilliseconds))" : ""
        }
        var text: String
        if tools.allSatisfy(\.kind.isCommand) {
            text = Self.list(tools.map { ShellCommandText.short($0.kind.command?.command ?? $0.summary) })
        } else if tools.allSatisfy(\.kind.isEdit) {
            text = Self.list(Self.fileNames(tools.flatMap(\.kind.editedPaths)))
        } else {
            let files = Self.fileNames(tools.flatMap(\.kind.readPaths))
            var counts = ToolCounts(tools.filter { !$0.kind.isRead }).phrases
            if !files.isEmpty { counts.insert(Self.list(files), at: 0) }
            text = counts.joined(separator: " · ")
        }
        if reasoningCount > 0, reasoningMilliseconds >= 1000 {
            text += " · thought \(DurationText.compact(reasoningMilliseconds))"
        }
        return text
    }

    /// `a, b, c, +2`.
    static func list(_ names: [String]) -> String {
        guard names.count > listedNames else { return names.joined(separator: ", ") }
        return (names.prefix(listedNames) + ["+\(names.count - listedNames)"]).joined(separator: ", ")
    }

    /// Distinct file names of `paths`, in order.
    static func fileNames(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.compactMap { path in
            guard !path.isEmpty else { return nil }
            let name = (path as NSString).lastPathComponent
            return seen.insert(name).inserted ? name : nil
        }
    }
}

/// Tools counted by kind, in the order of Codex: reads, searches, listings, edits, web requests, commands.
struct ToolCounts {
    var phrases: [String]

    init(_ tools: [ToolUse]) {
        let kinds: [(matches: (ToolKind) -> Bool, one: String, many: String)] = [
            (\.isRead, "read", "reads"),
            ({ if case .search = $0 { true } else { false } }, "search", "searches"),
            ({ if case .list = $0 { true } else { false } }, "listing", "listings"),
            (\.isEdit, "edit", "edits"),
            ({ switch $0 { case .webSearch, .webFetch: true; default: false } }, "web request", "web requests"),
            (\.isCommand, "command", "commands"),
        ]
        var phrases = kinds.compactMap { kind -> String? in
            let count = tools.count { kind.matches($0.kind) }
            return count > 0 ? plural(count, kind.one, kind.many) : nil
        }
        let other = tools.count { tool in !kinds.contains { $0.matches(tool.kind) } }
        if other > 0 { phrases.append(plural(other, "other call", "other calls")) }
        self.phrases = phrases
    }
}

private func plural(_ count: Int, _ one: String, _ many: String) -> String { "\(count) \(count == 1 ? one : many)" }

public extension ToolKind {
    var command: CommandRun? { if case let .command(run) = self { run } else { nil } }
    var isCommand: Bool { command != nil }
    var isRead: Bool { if case .read = self { true } else { false } }
    var isEdit: Bool { if case .edit = self { true } else { false } }
    var subagent: SubagentCall? { if case let .subagent(call) = self { call } else { nil } }
    var readPaths: [String] { if case let .read(paths) = self { paths } else { [] } }
    var editedPaths: [String] { if case let .edit(changes) = self { changes.map(\.path) } else { [] } }
}

public extension ConversationItem {
    var tool: ToolUse? { if case let .tool(tool) = content { tool } else { nil } }

    /// Assistant items a turn folds: text, reasoning, tools, plans.
    var isTurnContent: Bool {
        switch content {
        case .assistantText, .reasoning, .tool, .plan: true
        default: false
        }
    }

    var isSubagentTool: Bool { tool?.kind.subagent != nil }

    internal var isBlankText: Bool {
        if case let .assistantText(text) = content { text.allSatisfy(\.isWhitespace) } else { false }
    }

    /// Markdown of an item that can form the closing message of a turn.
    var closingText: String? {
        switch content {
        case let .assistantText(text), let .plan(text): text
        default: nil
        }
    }
}
