import AgentKit
import ClaudeKit
import Foundation
import HerdrKit

struct ClaudeConversationFeed {
    private(set) var transcript = Transcript()
    private var provisional: [ConversationItem] = []
    private var previous: [ConversationItem] = []
    private(set) var agents: [Subagent] = []
    private(set) var shells: [BackgroundShell] = []
    // A foreground Agent call returns its result only after the task has ended.
    private(set) var startedTasks: [String: String] = [:]

    mutating func restore(_ transcript: Transcript, emit: (AgentEvent) -> Void) {
        self.transcript = transcript
        previous = ClaudeConversation.items(transcript.entries)
        emit(.conversation(.reset(previous, isComplete: true)))
        if let title = transcript.title { emit(.conversation(.title(title))) }
        tasks(emit)
    }

    mutating func rewind(before id: String, emit: (AgentEvent) -> Void) {
        transcript.rewind(before: id)
        previous = ClaudeConversation.items(transcript.entries)
        emit(.conversation(.reset(previous, isComplete: true)))
        tasks(emit)
    }

    mutating func title(_ record: TranscriptRecord, emit: (AgentEvent) -> Void) {
        let previous = transcript.title
        transcript.apply(record)
        if transcript.title != previous { emit(.conversation(.title(transcript.title))) }
    }

    mutating func record(_ content: TranscriptEntry.Content, id: String = UUID().uuidString, emit: (AgentEvent) -> Void) {
        let entry = TranscriptEntry(id: id, timestamp: Date(), content: content)
        apply([.entry(entry)], emit: emit)
    }

    mutating func partial(_ event: AgentEvent, emit: (AgentEvent) -> Void) {
        switch event {
        case .message("assistant", let text):
            let item = ConversationItem(id: UUID().uuidString, timestamp: Date(), content: .assistantText(text), isProvisional: true)
            provisional.append(item)
            emit(.conversation(.upsert([item])))
        case .delta(let text):
            guard let last = provisional.last, case .assistantText(let existing) = last.content else { return }
            provisional[provisional.count - 1].content = .assistantText(existing + text)
            emit(.conversation(.appendText(itemID: last.id, part: .assistantText, text: text)))
        default: break
        }
    }

    mutating func finish(emit: (AgentEvent) -> Void) {
        for item in provisional {
            if case .assistantText(let text) = item.content { record(.assistantText(text), id: item.id, emit: emit) }
        }
        provisional.removeAll()
        emit(.conversation(.compacting(nil)))
    }

    mutating func receive(_ object: JSONValue, emit: (AgentEvent) -> Void) throws {
        guard var fields = object.objectValue else { return }
        if fields["subtype"] == "session_title_changed", let name = fields["title"]?.stringValue {
            title(.customTitle(name), emit: emit)
            return
        }
        if fields["subtype"] == "task_started", let tool = fields["tool_use_id"]?.stringValue,
           let id = fields["task_id"]?.stringValue, !id.isEmpty {
            startedTasks[tool] = id
            return
        }
        if fields["subtype"] == "task_notification", let id = fields["task_id"]?.stringValue {
            if let tool = fields["tool_use_id"]?.stringValue, startedTasks[tool] == id { startedTasks[tool] = nil }
            transcript.apply(.taskNotification(TaskNotification(
                id: fields["uuid"]?.stringValue ?? UUID().uuidString, taskID: id,
                toolUseID: fields["tool_use_id"]?.stringValue, outputFile: fields["output_file"]?.stringValue,
                status: fields["status"]?.stringValue.flatMap(TaskNotification.Status.init),
                summary: fields["summary"]?.stringValue ?? "", timestamp: Date()
            )))
            tasks(emit)
            return
        }
        if fields["subtype"] == "status", fields["status"] == "compacting" {
            emit(.conversation(.compacting(Compacting(trigger: nil, started: Date()))))
        }
        if fields["subtype"] == "compact_boundary" { emit(.conversation(.compacting(nil))) }
        if let result = fields["tool_use_result"] { fields["toolUseResult"] = result }
        if fields["timestamp"] == nil { fields["timestamp"] = .string(Date().ISO8601Format()) }
        // Prompts appear on submission. Claude may replay user input alongside tool results.
        let records = TranscriptParser.records(line: try JSONValue.object(fields).data()).filter { record in
            guard case .entry(let entry) = record else { return true }
            switch entry.content {
            case .userPrompt, .slashCommand: return false
            default: return true
            }
        }
        guard !records.isEmpty else { return }
        for case .entry(let entry) in records {
            if case .assistantText = entry.content, !provisional.isEmpty {
                let live = provisional.removeFirst()
                emit(.conversation(.remove([live.id])))
            }
        }
        apply(records, emit: emit)
        tasks(emit)
    }

    private mutating func apply(_ records: [TranscriptRecord], emit: (AgentEvent) -> Void) {
        var changes: [ConversationItem] = []
        for index in transcript.applyTrackingEntries(records) {
            let item = ClaudeConversation.item(at: index, in: transcript.entries)
            if index == previous.count {
                previous.append(item)
            } else {
                guard previous[index] != item else { continue }
                previous[index] = item
            }
            changes.append(item)
        }
        if !changes.isEmpty { emit(.conversation(.upsert(changes))) }
    }

    private mutating func tasks(_ emit: (AgentEvent) -> Void) {
        let updatedAgents = SubagentTracker.subagents(in: transcript)
        let updatedShells = BackgroundShellTracker.shells(in: transcript)
        if agents != updatedAgents {
            agents = updatedAgents
            emit(.conversation(.subagents(agents)))
        }
        if shells != updatedShells {
            shells = updatedShells
            emit(.conversation(.backgroundShells(shells)))
        }
    }
}
