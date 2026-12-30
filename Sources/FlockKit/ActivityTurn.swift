import AgentKit
import CryptoKit
import Foundation

/// A closed turn preserves only excerpts and tool facts. The live request queue remains authoritative.
struct ActivityTurn: Sendable {
    var request: String?
    var update: String?
    var tools = 0
    var failures = 0
    var files: [String] = []
    var commands: [String] = []
    var outcome: String?

    mutating func append(_ item: ConversationItem) {
        guard !item.isProvisional else { return }
        switch item.content {
        case .userPrompt(let prompt):
            request = SessionPreview.excerpt(prompt.text, bytes: 420, multiline: true)
        case .assistantText(let text), .plan(let text):
            if let line = SessionPreview.excerpt(text, bytes: 760, multiline: true) { update = line }
        case .tool(let tool):
            tools += 1
            if tool.hasFailed { failures += 1 }
            switch tool.kind {
            case .command(let run):
                if commands.count < 4 {
                    let first = run.command.prefix(40).split(whereSeparator: \.isWhitespace).first
                    let command = first.flatMap { $0.contains("=") ? nil : String($0) } ?? tool.name
                    commands.append(command + (run.exitCode.map { " (exit \($0))" } ?? ""))
                }
            case .edit(let changes) where tool.status == .completed:
                for file in changes.prefix(4 - files.count) {
                    let verb: String = switch file.operation {
                    case .add: "Added"
                    case .delete: "Deleted"
                    case .update: "Edited"
                    }
                    files.append("\(verb) \(file.path.suffix(80))")
                }
            case .read(let paths) where tool.status == .completed:
                for path in paths.prefix(4 - files.count) { files.append("Read \(path.suffix(80))") }
            default: break
            }
        case .turnEnded(let end):
            outcome = switch end.outcome {
            case .failed: "Failed"
            case .interrupted: "Interrupted"
            case .completed: nil
            }
        default: break
        }
    }

    var activity: String? {
        var facts = [String]()
        if let outcome { facts.append(outcome) }
        if tools > 0 { facts.append(tools == 1 ? "1 tool call" : "\(tools) tool calls") }
        if failures > 0 { facts.append("\(failures) failed") }
        facts += files + commands
        return facts.isEmpty ? nil : facts.joined(separator: " · ")
    }

    var isEmpty: Bool { request == nil && update == nil && tools == 0 && outcome == nil }
}

/// Track boundaries against the existing conversation array, without copying live deltas or tool output.
struct ActivityTimeline: Sendable {
    /// The ends of idle compactions are left out: nobody asked for these turns, and they hold nothing to catch up on.
    private(set) var ends: [Int] = []
    /// Index after the last turn that ended, idle compactions included.
    private var closed = 0
    /// Ends seen live during an idle compaction. A cancelled one of Claude Code leaves no other mark, and a rebuild must
    /// not shift the ordinals of the saved read boundary.
    private var idleEnds: Set<String> = []

    /// `whileIdle` marks the update as part of an idle compaction. A completed one is also known by its boundary.
    mutating func record(_ update: ConversationUpdate, conversation: Conversation, whileIdle: Bool = false) {
        switch update {
        case .reset, .remove:
            ends.removeAll(keepingCapacity: true)
            closed = 0
            // Replayed Antigravity transcripts contain prompts and replies without explicit turn ends.
            var prompt = false
            var reply = false
            for (index, item) in conversation.items.enumerated() {
                switch item.content {
                case .userPrompt:
                    if prompt && reply { close(at: index - 1) }
                    prompt = true
                    reply = false
                case .assistantText, .plan:
                    if !item.isProvisional { reply = true }
                case .turnEnded:
                    close(at: index, idle: isIdleCompaction(conversation.items[closed...index]))
                    prompt = false
                    reply = false
                default: break
                }
            }
            if case .reset(_, true) = update, prompt && reply {
                close(at: conversation.items.count - 1)
            }
        case .upsert(let items):
            guard items.contains(where: { if case .turnEnded = $0.content { true } else { false } }) else { return }
            for index in closed..<conversation.items.count {
                guard case .turnEnded = conversation.items[index].content else { continue }
                if whileIdle { idleEnds.insert(conversation.items[index].id) }
                close(at: index, idle: isIdleCompaction(conversation.items[closed...index]))
            }
        default: break
        }
    }

    private mutating func close(at index: Int, idle: Bool = false) {
        if !idle { ends.append(index) }
        closed = index + 1
    }

    private func isIdleCompaction(_ turn: ArraySlice<ConversationItem>) -> Bool {
        if let end = turn.last, idleEnds.contains(end.id) { return true }
        var compacted = false
        for item in turn {
            switch item.content {
            case .userPrompt: return false
            case .compaction(_, whileIdle: true): compacted = true
            default: break
            }
        }
        return compacted
    }

    // Providers can assign fresh item IDs during replay. The ordinal disambiguates repeated prompts.
    private func marker(_ conversation: Conversation, at n: Int) -> String {
        let start = n == 0 ? 0 : ends[n - 1] + 1
        var identity = conversation.items[ends[n]].id
        for item in conversation.items[start...ends[n]] {
            if case .userPrompt(let prompt) = item.content {
                identity = prompt.text
                break
            }
        }
        let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        return "\(n):\(digest)"
    }

    func latest(_ conversation: Conversation) -> String? {
        ends.indices.last.map { marker(conversation, at: $0) }
    }

    func count(_ conversation: Conversation, since checkpoint: String?) -> Int {
        guard let checkpoint, let n = Int(checkpoint.prefix(while: \.isNumber)),
              ends.indices.contains(n), marker(conversation, at: n) == checkpoint else { return ends.count }
        return ends.count - n - 1
    }

    func hasOpenTurn(_ conversation: Conversation) -> Bool {
        closed < conversation.items.count
    }

    // Anchor groups at the read boundary so adding a turn only changes the newest group.
    func window(_ conversation: Conversation, count: Int, page: Int) -> (turns: [ActivityTurn], page: Int, earlier: Bool) {
        let start = ends.count - count
        let total = count + (hasOpenTurn(conversation) ? 1 : 0)
        let firstRecent = max(0, (total - 1) / 4 - 1) * 4
        let page = min(max(0, page), (firstRecent + 7) / 8)
        let lower = max(0, firstRecent - page * 8)
        let upper = page == 0 ? total : firstRecent - (page - 1) * 8
        var turns = [ActivityTurn]()
        for n in (start + lower)..<(start + upper) {
            let first = n == 0 ? 0 : ends[n - 1] + 1
            let last = n == ends.count ? conversation.items.count : ends[n] + 1
            var turn = ActivityTurn()
            for item in conversation.items[first..<last] { turn.append(item) }
            if !turn.isEmpty { turns.append(turn) }
        }
        return (turns, page, lower > 0)
    }
}

extension Array where Element == ActivityTurn {
    func chunkInputs() -> [String] {
        stride(from: 0, to: count, by: 4).map { start in
            let batch = self[start...].prefix(4)
            let budget = 2200 / batch.count
            return batch.map { turn in
                let prompt = turn.request.flatMap { SessionPreview.excerpt($0, bytes: budget / 4) }
                let update = turn.update.flatMap { SessionPreview.excerpt($0, bytes: budget / 2) }
                let facts = turn.activity.flatMap { SessionPreview.excerpt($0, bytes: budget / 4) }
                return [prompt.map { "User: " + $0 }, update.map { "Agent: " + $0 }, facts].compactMap { $0 }.joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
    }
}
