import AgentKit
import Foundation
import HerdrKit

/// Conversation of one Codex thread, assembled from history pages and live notifications. Pure.
///
/// Contract:
/// - `loadHistory(_:isComplete:)` takes one page of `thread/turns/list` (`itemsView: full`), newest turn first, each
///   page older than the one before; it returns the `.reset` with every item known so far, oldest first, then a
///   changed shell list.
///   A page never overrides what arrived live: an item seen in a notification keeps its live version, and a turn that
///   ended live never becomes active again.
/// - `handle(method:params:)` returns the updates for one notification of the thread; notifications it does not
///   use return none. A notification it cannot decode gives a warning notice with id `decode:<method>`.
/// - Every finished turn ends in a `turnEnded` item with id `turnEnd:<turnId>`. The end of a turn also ends the active
///   turn started for it (`rootTurnId`, the inner turn of a review), which never completes on its own.
/// - `asyncQuestions` holds the questions of every async question message seen, by item id (`AsyncQuestions`).
/// - At turn end, running tools of the turn close: interrupted on an interrupted or failed turn, completed on a
///   completed turn, except commands, whose output and completion may still follow (background terminals).
/// - A new item of a turn that already ended (a subagent completing after the root turn, Q12) joins that turn, through a
///   `.reset`, so the turn stays ended: before the first item of the turn that started after it, else right before its
///   `turnEnded` item; without a start time, before the closing text of the turn. An item already shown updates in
///   place.
/// - Background shells (`BackgroundTerminals`): every change of the shell list yields `.backgroundShells` with the
///   whole list, after the item updates of the same notification, history page or `listed` call. Output deltas
///   never change the list.
/// - A listed process whose command item no history page holds (`thread/turns/list` omits it while it runs) shows as
///   a running command item inside its turn, placed as a late item (`listed(_:origins:)`), so the ended turn folds it
///   like any tool; without a known turn it joins the latest ended turn until its completion names the turn.
/// - Subagents (`CodexSubagents`): after each change that adds, replaces or removes items, and after a change of the
///   subagent threads (`subagentThreads(_:)`, `activeSubagents(_:)`), a changed list follows as `.subagents` and the
///   starting tools whose state changed as `.upsert`; a turn end leaves the starting tools of v2 subagents running.
/// - An `agentMessage` is provisional (`ConversationItem.isProvisional`) from `item/started` until `item/completed`,
///   the next user prompt, or the end of the turn. A new ordinary response in the same turn supersedes an
///   unfinished stream from a failed attempt. Async questions have an independent lifetime.
struct ThreadConversation {
    private(set) var conversation = Conversation()
    /// Turn that runs now; target of `turn/steer` and `turn/interrupt`.
    private(set) var activeTurnID: String?
    /// Turn the active turn was started for (`rootTurnId`); a review runs an inner turn that ends with its outer turn.
    private var activeRootTurnID: String?
    private var liveUsage: LiveTurnUsage?
    private var threadTokens = 0
    /// Questions of async question messages by item id; the messages themselves show as assistant text.
    private(set) var asyncQuestions: [String: [WireAsyncQuestion]] = [:]
    private(set) var subagents = CodexSubagents()
    private var activityDirectories: [String] = []
    private var turnOfItem: [String: String] = [:]
    /// Items from notifications; newer than any history page that arrives later.
    private var liveItems: Set<String> = []
    private var hasTurnState = false
    private var terminals = BackgroundTerminals()
    /// Subscription precedes history and the terminal list. Retain only the latest poll until its command arrives.
    private var pendingPolls: [String: (process: String, date: Date)] = [:]
    /// Command items `listed` placed in the latest ended turn for want of their own; their completion moves them.
    private var guessedTurn: Set<String> = []
    private var pendingCompaction: ConversationItem?
    private var warningCount = 0
    private var retries: [String: WireTurnError] = [:]
    private var recoveries: [String: Int] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    var items: [ConversationItem] { conversation.items }

    /// History pages and unordered terminal lists fill gaps behind newer observations.
    mutating func applyActivity(to status: inout SessionStatus, older: Bool = false) {
        guard !activityDirectories.isEmpty else { return }
        let newer = older ? status.recentDirectories : nil
        for path in activityDirectories { status.recordActivity(directory: path) }
        for path in (newer ?? []).reversed() { status.recordActivity(directory: path) }
        activityDirectories.removeAll()
    }

    mutating func recordUsage(_ event: WireTokenUsageEvent) {
        // Rate-limit updates can replay the previous request, including at the start of the next turn.
        guard event.tokenUsage.total.totalTokens > threadTokens else { return }
        threadTokens = event.tokenUsage.total.totalTokens
        guard let id = event.turnId, id == activeTurnID || id == activeRootTurnID else { return }
        liveUsage?.add(event.tokenUsage.last)
    }

    var idleSince: Date? {
        guard activeTurnID == nil else { return nil }
        return items.last { if case .turnEnded = $0.content { true } else { false } }?.timestamp
    }

    /// Turn of an item; `rewind` reverts to before the turn of a prompt.
    func turn(of itemID: String) -> String? { turnOfItem[itemID] }

    /// Starts over before reloading history (after `thread/reverted` or a reconnect).
    mutating func clear() -> [ConversationUpdate] {
        let wasCompacting = conversation.compacting != nil
        let title = conversation.title
        let shells = conversation.backgroundShells
        let threads = subagents.threads, active = subagents.active, ended = subagents.ended
        let reports = subagents.threadReports
        // Resume can replay usage before the first history page clears the transcript.
        let previousTokens = threadTokens
        self = ThreadConversation(now: now)
        threadTokens = previousTokens
        if title != nil { conversation.apply(.title(title)) }
        // Kept until the reload computes the list again, so a list that turns empty is still published.
        if !shells.isEmpty { conversation.apply(.backgroundShells(shells)) }
        subagents.threads = threads
        subagents.active = active
        subagents.ended = ended
        subagents.threadReports = reports
        return wasCompacting ? [.compacting(nil)] : []
    }

    /// Process of the command item `itemID`, for `thread/backgroundTerminals/terminate`.
    func processID(ofShell itemID: String) -> String? { terminals.processID(of: itemID) }

    /// Applies a complete `thread/backgroundTerminals/list` result: a `.reset` when it places command items, then
    /// `.backgroundShells` when the shell list changed. `origins` gives the turn of listed items (`RolloutCallOrigins`).
    mutating func listed(
        _ terminals: [WireBackgroundTerminal], origins: [String: RolloutCallOrigins.Origin] = [:]
    ) -> [ConversationUpdate] {
        self.terminals.listed(terminals)
        activityDirectories = terminals.compactMap(\.cwd)
        var updates: [ConversationUpdate] = []
        if let placed = placeListed(terminals, origins: origins) {
            conversation.apply(placed)
            updates.append(placed)
        }
        return updates + (publishShells().map { [$0] } ?? [])
    }

    /// Listed processes whose command item no page holds (`thread/turns/list` omits it while it runs).
    func unplacedShells(_ terminals: [WireBackgroundTerminal]) -> Set<String> {
        let known = Set(conversation.items.map(\.id))
        return Set(terminals.map(\.itemId).filter { !known.contains($0) })
    }

    /// The `.reset` that shows a running command item for each listed process without one, inside its turn: the turn
    /// of `origins`, else the latest ended turn (moved to its own turn at its completion). Nil when nothing is placed.
    private mutating func placeListed(
        _ terminals: [WireBackgroundTerminal], origins: [String: RolloutCallOrigins.Origin]
    ) -> ConversationUpdate? {
        var items = conversation.items
        let missing = unplacedShells(terminals)
        var placedAny = false
        for terminal in terminals where missing.contains(terminal.itemId) {
            let origin = origins[terminal.itemId]
            let own = origin.flatMap { origin in items.firstIndex { $0.id == "turnEnd:\(origin.turnID)" } }
            guard let end = own ?? items.lastIndex(where: { if case .turnEnded = $0.content { true } else { false } }) else { continue }
            var tool = ToolUse(
                id: terminal.itemId, name: "commandExecution",
                kind: .command(CommandRun(command: terminal.command, cwd: terminal.cwd)), summary: terminal.command
            )
            tool.terminal = terminalActivity(id: terminal.itemId, process: terminal.processId, started: origin?.started)
            let item = ConversationItem(id: terminal.itemId, timestamp: origin?.started, content: .tool(tool))
            items.insert(item, at: Self.position(of: item, inTurnEndingAt: end, in: items))
            if own != nil, let origin {
                turnOfItem[terminal.itemId] = origin.turnID
            } else {
                guessedTurn.insert(terminal.itemId)
            }
            placedAny = true
        }
        return placedAny ? .reset(items, isComplete: conversation.isComplete) : nil
    }

    /// The user stopped the shells `itemIDs`: their failed completions show as stopped. Nil when the list stays the same.
    mutating func terminating(_ itemIDs: [String]) -> ConversationUpdate? {
        for id in itemIDs { terminals.terminating(id) }
        return publishShells()
    }

    /// `.backgroundShells` when the derived list differs from the published one, applied.
    private mutating func publishShells() -> ConversationUpdate? {
        guard !terminals.isEmpty || !conversation.backgroundShells.isEmpty else { return nil }
        let items = Dictionary(conversation.items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let shells = terminals.shells { items[$0] }
        guard shells != conversation.backgroundShells else { return nil }
        let update = ConversationUpdate.backgroundShells(shells)
        conversation.apply(update)
        return update
    }

    /// Nickname and role of subagent threads; the updates when the subagents change.
    mutating func subagentThread(_ threadID: String, _ info: CodexSubagents.ThreadInfo) -> [ConversationUpdate] {
        guard subagents.threads[threadID] != info else { return [] }
        subagents.threads[threadID] = info
        return subagentUpdates()
    }

    /// Status of the latest turn of subagent thread `threadID`; its end finishes a subagent the items show running.
    mutating func subagentTurn(_ threadID: String, status: String) -> [ConversationUpdate] {
        let end = CodexSubagents.end(status)
        guard subagents.ended[threadID] != end else { return [] }
        subagents.ended[threadID] = end
        return subagentUpdates()
    }

    /// Report of subagent thread `threadID` (`report` of its conversation); the updates when the subagents change.
    mutating func subagentReport(_ threadID: String, _ text: String?) -> [ConversationUpdate] {
        guard let text, subagents.threadReports[threadID] != text else { return [] }
        subagents.threadReports[threadID] = text
        return subagentUpdates()
    }

    /// Closing message of the latest ended turn: its last assistant text; nil when that turn ended without one. The
    /// report of a subagent thread, since 0.177.4 sends the parent no final answer over the app-server.
    var report: String? {
        guard let end = items.lastIndex(where: { if case .turnEnded = $0.content { true } else { false } }) else { return nil }
        for item in items[..<end].reversed() {
            switch item.content {
            case let .assistantText(text): return text
            case .turnEnded, .userPrompt: return nil
            default: continue
            }
        }
        return nil
    }

    /// Subagent threads that run a turn now; the updates when the subagents change.
    mutating func activeSubagents(_ threads: Set<String>) -> [ConversationUpdate] {
        guard subagents.active != threads else { return [] }
        subagents.active = threads
        return subagentUpdates()
    }

    /// Applies the subagent state to the items: the changed starting tools, then the list when it changed.
    private mutating func subagentUpdates() -> [ConversationUpdate] {
        let (items, list) = subagents.apply(to: conversation.items)
        var updates: [ConversationUpdate] = []
        let changed = zip(conversation.items, items).compactMap { old, new in old == new ? nil : new }
        if !changed.isEmpty { updates.append(.upsert(changed)) }
        if list != conversation.subagents { updates.append(.subagents(list)) }
        conversation.apply(updates)
        return updates
    }

    /// The `.reset` with every item known so far, then `.subagents` when the list changed.
    mutating func loadHistory(_ turns: [WireTurn], isComplete: Bool) -> [ConversationUpdate] {
        var older: [ConversationItem] = []
        let current = Dictionary(conversation.items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        // Pages arrive newest first, after any commands already received live.
        // An interrupted rollout can leave older turns marked in progress. Only the newest turn
        // can establish activity, and live notifications take precedence over the history snapshot.
        if !hasTurnState, let newest = turns.first {
            hasTurnState = true
            if newest.status == "inProgress" {
                activeTurnID = newest.id
                activeRootTurnID = newest.rootTurnId
            }
        }
        activityDirectories.removeAll()
        for turn in turns.reversed() {
            // As at a live turn end, only a completed turn leaves commands running.
            let completed = turn.status == "completed"
            for item in turn.items ?? [] {
                if item.id == pendingCompaction?.id { continue }
                turnOfItem[item.id] = turn.id
                record(item, updateDirectory: !liveItems.contains(item.id))
                var mapped = mappedItem(item)
                if liveItems.contains(item.id), let live = current[item.id] {
                    mapped = Self.merged(live, fallback: mapped)
                }
                if completed, case let .tool(tool) = mapped.content, tool.status == .running { terminals.adopt(item.id) }
                older.append(mapped)
            }
            if let end = current["turnEnd:\(turn.id)"] {
                older.append(end)
            } else if turn.status != "inProgress" {
                older.append(turnEndItem(turn, usage: nil))
            }
        }
        let olderIDs = Set(older.map(\.id))
        let merged = older + conversation.items.filter { !olderIDs.contains($0.id) }
        let (items, list) = subagents.apply(to: merged)
        var updates = [ConversationUpdate.reset(items, isComplete: isComplete)]
        if list != conversation.subagents { updates.append(.subagents(list)) }
        conversation.apply(updates)
        return updates + (publishShells().map { [$0] } ?? [])
    }

    // A replayed turn end published as an upsert would look like a new reply.
    mutating func restoreUsage(_ usage: [String: TurnUsage]) -> ConversationUpdate? {
        guard !usage.isEmpty else { return nil }
        var changes: [ConversationItem] = []
        for var item in items {
            guard case .turnEnded(var end) = item.content, !liveItems.contains(item.id),
                  let saved = usage[String(item.id.dropFirst("turnEnd:".count))], end.usage != saved else { continue }
            end.usage = saved
            item.content = .turnEnded(end)
            changes.append(item)
        }
        guard !changes.isEmpty else { return nil }
        conversation.apply(.upsert(changes))
        return .reset(items, isComplete: conversation.isComplete)
    }

    /// Shows `text` as the notice `problem:<id>`, or removes that notice when `text` is nil; nil when nothing changes.
    mutating func problem(_ id: String, _ text: String?, kind: Notice.Kind = .apiError) -> ConversationUpdate? {
        let itemID = "problem:\(id)"
        let update: ConversationUpdate
        if let text {
            update = .upsert([ConversationItem(id: itemID, timestamp: now(), content: .notice(Notice(kind: kind, text: text)))])
        } else {
            guard conversation.items.contains(where: { $0.id == itemID }) else { return nil }
            update = .remove([itemID])
        }
        conversation.apply(update)
        return update
    }

    /// Applies an update of items only this app shows (slash commands run from the chat and their output). History
    /// pages keep such items after the items they load; `clear` drops them.
    mutating func local(_ update: ConversationUpdate) {
        conversation.apply(update)
    }

    /// Shows the warning `decode:<method>` for a notification of `method` that does not decode.
    mutating func unreadable(_ method: String, _ error: Error) -> ConversationUpdate {
        let update = unreadableNotice(method, error)
        conversation.apply(update)
        return update
    }

    private func unreadableNotice(_ method: String, _ error: Error) -> ConversationUpdate {
        let text = "Flock could not read the Codex event \(method), so this chat may miss content: \(error)"
        return .upsert([ConversationItem(id: "decode:\(method)", timestamp: now(), content: .notice(Notice(kind: .warning, text: text)))])
    }

    mutating func handle(method: String, params: JSONValue) -> [ConversationUpdate] {
        activityDirectories.removeAll()
        var updates: [ConversationUpdate]
        do {
            updates = try self.updates(method: method, params: params)
        } catch {
            updates = [unreadableNotice(method, error)]
        }
        for update in updates {
            if case let .upsert(items) = update { liveItems.formUnion(items.map(\.id)) }
        }
        conversation.apply(updates)
        if updates.contains(where: \.changesItems) { updates += subagentUpdates() }
        guard Self.changesShells(method) else { return updates }
        return updates + (publishShells().map { [$0] } ?? [])
    }

    private static func changesShells(_ method: String) -> Bool {
        ["item/started", "item/completed", "turn/completed"].contains(method)
    }

    mutating func reconcileIdle() -> ConversationUpdate {
        activeTurnID = nil
        activeRootTurnID = nil
        hasTurnState = true
        pendingCompaction = nil
        conversation.apply(.compacting(nil))
        return .compacting(nil)
    }

    private mutating func finishCompaction(_ item: ConversationItem) -> [ConversationUpdate] {
        pendingCompaction = nil
        let late = turnOfItem[item.id].flatMap { lateItem(item, ofEndedTurn: $0) }
        return [.compacting(nil), late ?? .upsert([item])]
    }

    private mutating func updates(method: String, params: JSONValue) throws -> [ConversationUpdate] {
        switch method {
        case "item/started", "item/completed":
            let event = try params.decode(WireItemEvent.self)
            // An older background process can finish after a newer command started.
            let known = turnOfItem[event.item.id] != nil || guessedTurn.contains(event.item.id) || liveItems.contains(event.item.id)
            record(event.item, updateDirectory: !known)
            if let turnID = event.turnId { turnOfItem[event.item.id] = turnID }
            var item = mappedItem(event.item)
            if case .userPrompt = item.content, let previous = conversation.items.first(where: { $0.id == item.id }) {
                item = Self.merged(item, fallback: previous)
            }
            if case .contextCompaction = event.item.body {
                if method == "item/started" {
                    if event.turnId == nil { turnOfItem[item.id] = activeTurnID }
                    pendingCompaction = item
                    return [.compacting(Compacting(trigger: nil, started: now()))]
                }
                return finishCompaction(item)
            }
            if let turnID = event.turnId, let late = lateItem(item, ofEndedTurn: turnID) { return [late] }
            if method == "item/started", case .agentMessage = event.item.body { item.isProvisional = true }
            var changed: [ConversationItem] = []
            // A steer can interrupt a reply without an item/completed event. A repeated prompt event
            // must not close the reply that followed the prompt.
            if case .userPrompt = item.content, !conversation.items.contains(where: { $0.id == item.id }) {
                for var reply in conversation.items where reply.isProvisional {
                    reply.isProvisional = false
                    changed.append(reply)
                }
            }
            changed.append(item)
            // Background commands and subagents can finish while the model is still unavailable.
            switch event.item.body {
            case .agentMessage, .reasoning, .plan:
                var updates = resolveRetry(event.turnId)
                // A transparent retry gets a new ID without an error or completion for the abandoned stream.
                if item.isProvisional, !known, let turnID = event.turnId, asyncQuestions[item.id] == nil,
                   let abandoned = conversation.items.last(where: {
                       $0.isProvisional && turnOfItem[$0.id] == turnID && asyncQuestions[$0.id] == nil
                   }) {
                    updates.append(.remove([abandoned.id]))
                }
                return updates + [.upsert(changed)]
            case .commandExecution, .fileChange, .mcpToolCall, .dynamicToolCall, .webSearch, .collabAgentToolCall:
                if method == "item/started", !known { return resolveRetry(event.turnId) + [.upsert(changed)] }
                return [.upsert(changed)]
            default:
                return [.upsert(changed)]
            }
        case "item/agentMessage/delta":
            return try delta(params, .assistantText)
        case "item/reasoning/summaryTextDelta":
            return try delta(params, .reasoningSummary)
        case "item/reasoning/textDelta":
            return try delta(params, .reasoningText)
        case "item/reasoning/summaryPartAdded":
            guard let itemID = params["itemId"]?.stringValue, (params["summaryIndex"]?.intValue ?? 0) > 0 else { return [] }
            return [.appendText(itemID: itemID, part: .reasoningSummary, text: "\n\n")]
        case "item/plan/delta":
            return try delta(params, .plan)
        case "item/commandExecution/terminalInteraction":
            // Codex reports an empty poll only after the wait returns with the process still running.
            let event = try params.decode(WireTerminalInteraction.self)
            guard event.stdin.isEmpty else { return [] }
            guard let process = terminals.processID(of: event.itemId) else {
                pendingPolls[event.itemId] = (event.processId, now())
                return []
            }
            guard process == event.processId,
                  var item = items.last(where: { $0.id == event.itemId }), case var .tool(tool) = item.content,
                  tool.status == .running else { return [] }
            tool.terminal?.lastPoll = now()
            item.content = .tool(tool)
            return [.upsert([item])]
        case "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            return try delta(params, .toolOutput)
        case "turn/started":
            let event = try params.decode(WireTurnEvent.self)
            hasTurnState = true
            // Review requests run under the inner ID, but only the outer turn completes.
            let root = event.turn.rootTurnId ?? event.turn.id
            if liveUsage?.id != root { liveUsage = LiveTurnUsage(id: root) }
            activeTurnID = event.turn.id
            activeRootTurnID = event.turn.rootTurnId
            return []
        case "turn/completed":
            let event = try params.decode(WireTurnEvent.self)
            return completeTurn(event.turn)
        case "turn/plan/updated":
            let event = try params.decode(WirePlanUpdate.self)
            turnOfItem["plan:\(event.turnId)"] = event.turnId
            return [.upsert([planItem(event)])]
        case "thread/name/updated":
            let event = try params.decode(WireThreadName.self)
            return [.title(event.threadName)]
        case "thread/compacted":
            guard let pendingCompaction else { return [.compacting(nil)] }
            return finishCompaction(pendingCompaction)
        case "error":
            let event = try params.decode(WireErrorEvent.self)
            let turnID = event.turnId ?? activeTurnID ?? "thread"
            let retrying = event.willRetry == true
            retries[turnID] = retrying ? event.error : nil
            var text = event.error.displayText
            if retrying, !text.localizedCaseInsensitiveContains("reconnecting"), !text.localizedCaseInsensitiveContains("retry") {
                text = "Retrying · " + text
            }
            return [errorUpdate(turnID, retrying ? .warning : .apiError, text)]
        case "warning":
            let event = try params.decode(WireMessage.self)
            warningCount += 1
            let item = ConversationItem(
                id: "warning:\(warningCount)", timestamp: now(), content: .notice(Notice(kind: .warning, text: event.message))
            )
            return [.upsert([item])]
        case ApprovalReview.completed:
            let review = try params.decode(ApprovalReview.self)
            guard review.timedOut else { return [] }
            let command = review.command
            let text = command == nil ? "Approval review timed out: \(review.summary)" : "Approval review timed out"
            let notice = Notice(kind: .warning, text: text, command: command)
            return [.upsert([ConversationItem(id: "review:\(review.reviewId)", timestamp: now(), content: .notice(notice))])]
        default:
            return []
        }
    }

    /// The `.reset` that places a new item of an ended turn before the end of that turn; nil for an item already shown
    /// or a turn without `turnEnded` item.
    private mutating func lateItem(_ item: ConversationItem, ofEndedTurn turnID: String) -> ConversationUpdate? {
        var items = conversation.items
        if guessedTurn.remove(item.id) != nil { items.removeAll { $0.id == item.id } }
        guard !items.contains(where: { $0.id == item.id }),
              let end = items.firstIndex(where: { $0.id == "turnEnd:\(turnID)" }) else { return nil }
        liveItems.insert(item.id)
        var placed = items
        placed.insert(item, at: Self.position(of: item, inTurnEndingAt: end, in: items))
        return .reset(placed, isComplete: conversation.isComplete)
    }

    /// Index for a late `item` in the turn whose `turnEnded` item is at `end`: before the first item of the turn that
    /// started after it; without a start time, before the closing text of the turn (its trailing assistant text and
    /// plans), where a tool of the turn ran.
    private static func position(of item: ConversationItem, inTurnEndingAt end: Int, in items: [ConversationItem]) -> Int {
        let start = items[..<end].lastIndex { if case .turnEnded = $0.content { true } else { false } }.map { $0 + 1 } ?? 0
        if let started = item.timestamp {
            return items[start..<end].firstIndex { ($0.timestamp ?? .distantPast) > started } ?? end
        }
        var index = end
        while index > start {
            switch items[index - 1].content {
            case .assistantText, .plan: index -= 1
            default: return index
            }
        }
        return index
    }

    private mutating func record(_ item: WireItem, updateDirectory: Bool) {
        switch item.body {
        case let .agentMessage(_, _, questions?): asyncQuestions[item.id] = questions
        case let .commandExecution(command):
            if updateDirectory, let cwd = command.cwd { activityDirectories.append(cwd) }
            if let process = command.processId { terminals.record(itemID: item.id, processID: process) }
        case let .fileChange(changes, "completed"):
            for change in changes {
                for path in [change.path, change.kind.move_path].compactMap({ $0 }) where path.hasPrefix("/") {
                    activityDirectories.append((path as NSString).deletingLastPathComponent)
                }
            }
        default: break
        }
        subagents.record(item)
    }

    private mutating func terminalActivity(id: String, process: String, started: Date?) -> ToolUse.TerminalActivity {
        let pending = pendingPolls.removeValue(forKey: id)
        let poll = pending?.process == process ? pending?.date : nil
        var activity = ToolUse.TerminalActivity(started: started ?? poll ?? now())
        activity.lastPoll = poll
        return activity
    }

    private mutating func mappedItem(_ wire: WireItem) -> ConversationItem {
        var item = ItemMapper.map(wire)
        if case let .commandExecution(command) = wire.body, let process = command.processId,
           case var .tool(tool) = item.content, tool.status == .running {
            tool.terminal = terminalActivity(id: item.id, process: process, started: item.timestamp)
            item.content = .tool(tool)
        }
        return item
    }

    // Live events and saved history can each omit attachments or the client ID.
    private static func merged(_ item: ConversationItem, fallback: ConversationItem) -> ConversationItem {
        guard case var .userPrompt(prompt) = item.content,
              case let .userPrompt(old) = fallback.content else { return item }
        prompt.clientID = prompt.clientID ?? old.clientID
        if prompt.imageAttachments.count < old.imageAttachments.count {
            prompt.images = old.images
            prompt.imagePaths = old.imagePaths
            prompt.separateImagePathIndices = old.separateImagePathIndices
        }
        prompt.audio = prompt.audio ?? old.audio
        var result = item
        result.content = .userPrompt(prompt)
        return result
    }

    private func errorUpdate(_ turnID: String, _ kind: Notice.Kind, _ text: String) -> ConversationUpdate {
        let suffix = recoveries[turnID].map { ":\($0)" } ?? ""
        let notice = Notice(kind: kind, text: text)
        return .upsert([ConversationItem(id: "error:\(turnID)\(suffix)", timestamp: now(), content: .notice(notice))])
    }

    private mutating func resolveRetry(_ turnID: String?) -> [ConversationUpdate] {
        guard let turnID, let retry = retries.removeValue(forKey: turnID) else { return [] }
        let update = errorUpdate(turnID, .info, "Resolved · \(retry.reason ?? "Response resumed")")
        recoveries[turnID, default: 0] += 1
        return [update]
    }

    private mutating func delta(_ params: JSONValue, _ part: ConversationUpdate.TextPart) throws -> [ConversationUpdate] {
        let event = try params.decode(WireDelta.self)
        let resolved = part == .toolOutput || event.delta.isEmpty ? [] : resolveRetry(event.turnId)
        return resolved + [.appendText(itemID: event.itemId, part: part, text: event.delta)]
    }

    private mutating func completeTurn(_ turn: WireTurn) -> [ConversationUpdate] {
        let innerID = activeRootTurnID == turn.id ? activeTurnID : nil
        if activeTurnID == turn.id || activeRootTurnID == turn.id {
            activeTurnID = nil
            activeRootTurnID = nil
        }
        hasTurnState = true
        pendingPolls.removeAll()
        var closed: [ConversationItem] = []
        for item in conversation.items {
            // A poll belongs to the current turn even when the original command belongs to an earlier one.
            if case var .tool(tool) = item.content, tool.terminal?.lastPoll != nil,
               turnOfItem[item.id] != turn.id || turn.status == "completed" {
                tool.terminal?.lastPoll = nil
                var updated = item
                updated.content = .tool(tool)
                closed.append(updated)
            }
            guard turnOfItem[item.id] == turn.id, !subagents.startsSubagent(item.id) else { continue }
            if item.isProvisional {
                var ended = item
                ended.isProvisional = false
                closed.append(ended)
                continue
            }
            guard case var .tool(tool) = item.content, tool.status == .running else { continue }
            switch turn.status {
            case "completed":
                // A unified-exec command keeps running past its turn as a background shell.
                if terminals.processID(of: item.id) != nil {
                    terminals.adopt(item.id)
                    continue
                }
                if case .command = tool.kind { continue }
                tool.status = .completed
            default:
                tool.status = .interrupted
            }
            var updated = item
            updated.content = .tool(tool)
            closed.append(updated)
        }
        var updates: [ConversationUpdate] = closed.isEmpty ? [] : [.upsert(closed)]
        // An interrupted compaction can end without item/completed.
        if let pendingCompaction, let owner = turnOfItem[pendingCompaction.id],
           owner == turn.id || owner == innerID {
            self.pendingCompaction = nil
            updates.append(.compacting(nil))
        }
        var errorID = turn.id
        if let innerID, innerID != turn.id {
            if retries[innerID] != nil, retries[turn.id] == nil {
                errorID = innerID
            } else {
                updates += finishRetry(innerID, status: turn.status, error: nil)
            }
        }
        updates += finishRetry(errorID, status: turn.status, error: turn.error)
        var end = turnEndItem(turn, usage: liveUsage?.id == turn.id ? liveUsage?.usage : nil)
        if end.timestamp == nil { end.timestamp = now() }
        updates.append(.upsert([end]))
        return updates
    }

    private mutating func finishRetry(_ id: String, status: String, error: WireTurnError?) -> [ConversationUpdate] {
        defer {
            retries[id] = nil
            recoveries[id] = nil
        }
        if status == "completed" { return resolveRetry(id) }
        if status == "failed", let error { return [errorUpdate(id, .apiError, error.displayText)] }
        guard let retry = retries[id] else { return [] }
        let failed = status == "failed"
        let outcome = failed ? "Retry failed" : "Retry interrupted"
        let text = retry.details.isEmpty ? outcome : outcome + " · " + retry.details
        return [errorUpdate(id, failed ? .apiError : .info, text)]
    }

    private func turnEndItem(_ turn: WireTurn, usage: TurnUsage?) -> ConversationItem {
        let outcome: TurnEnd.Outcome = switch turn.status {
        case "interrupted": .interrupted
        case "failed": .failed
        default: .completed
        }
        let timestamp = turn.completedAt.map { Date(timeIntervalSince1970: $0) }
        return ConversationItem(
            id: "turnEnd:\(turn.id)", timestamp: timestamp,
            content: .turnEnded(TurnEnd(outcome: outcome, durationMilliseconds: turn.durationMs, usage: usage))
        )
    }

    /// `update_plan` checklist as one tool item per turn, updated in place.
    private func planItem(_ event: WirePlanUpdate) -> ConversationItem {
        let marks = ["completed": "[x]", "inProgress": "[~]"]
        var lines = event.plan.map { "- \(marks[$0.status] ?? "[ ]") \($0.step)" }
        if let explanation = event.explanation, !explanation.isEmpty { lines.insert(explanation, at: 0) }
        let done = event.plan.count { $0.status == "completed" }
        let tool = ToolUse(
            id: "plan:\(event.turnId)", name: "update_plan", kind: .taskList, summary: "\(done)/\(event.plan.count) done",
            input: (try? JSONValue(encoding: event.plan.map { ["step": $0.step, "status": $0.status] })) ?? .null,
            status: event.plan.allSatisfy { $0.status == "completed" } ? .completed : .running,
            output: lines.joined(separator: "\n")
        )
        return ConversationItem(id: tool.id, timestamp: now(), content: .tool(tool))
    }
}

private extension ConversationUpdate {
    /// The update adds, replaces or removes items.
    var changesItems: Bool {
        switch self {
        case .reset, .upsert, .remove: true
        default: false
        }
    }
}

private extension WireTurnError {
    var reason: String? {
        let category: String? = switch codexErrorInfo?.stringValue {
        case "flexUnavailable": "Flex capacity unavailable"
        case "policyCapacityUnavailable": "Policy capacity unavailable"
        case "serverOverloaded": "Server overloaded"
        case "rateLimitExceeded": "Rate limit exceeded"
        case "usageLimitExceeded": "Usage limit exceeded"
        case "internalServerError": "Internal server error"
        default: nil
        }
        if let category { return category }
        if let entry = codexErrorInfo?.objectValue?.first {
            let label: String? = switch entry.key {
            case "httpConnectionFailed": "Connection failed"
            case "responseStreamConnectionFailed": "Couldn’t connect to the response stream"
            case "responseStreamDisconnected": "Response stream disconnected"
            case "responseTooManyFailedAttempts": "Too many failed attempts"
            default: nil
            }
            if let label {
                return label + (entry.value["httpStatusCode"]?.intValue.map { " (HTTP \($0))" } ?? "")
            }
        }
        return nil
    }

    var details: String { formatted(prefix: "") }
    var displayText: String { formatted(prefix: message) }

    private func formatted(prefix: String) -> String {
        var text = prefix
        for part in [reason, additionalDetails?.trimmingCharacters(in: .whitespacesAndNewlines)].compactMap({ $0 }) {
            if !part.isEmpty, !text.localizedCaseInsensitiveContains(part) { text += (text.isEmpty ? "" : "\n") + part }
        }
        return text
    }
}
