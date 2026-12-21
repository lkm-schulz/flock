import AgentKit
import Foundation
import HerdrKit

/// Builds conversation items from `transcript_full.jsonl` of one Antigravity CLI conversation
/// (`~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/`).
///
/// Step records (verified with agy 1.5.24, fixture `transcript_full.jsonl`):
/// - `USER_INPUT`: `content` wraps the prompt in `<USER_REQUEST>`, followed by metadata blocks.
/// - `PLANNER_RESPONSE`: `content` (reply text), `thinking`, `tool_calls[] {name, args}`, `model`. Written before its
///   tools run, also while an approval is pending.
/// - `GENERIC`: the result of the next tool call, in call order; `status` `DONE`, `ERROR` (with `error`) or `CANCELED`.
/// - `ERROR_MESSAGE`: an error of the harness.
///
/// Contract:
/// - Pure value; `consume` takes complete lines in file order and returns the items it added or changed, in order.
/// - Item ids derive from step indices, so they are stable across re-reads of the file. The tool of call `j` of the
///   planner step `k` has id `tool-<k+1+j>`, which equals the `stepIdx` of its `PreToolUse` hook.
/// - A planner step without tool calls ends the turn (the CLI stops with `NO_TOOL_CALL`); a canceled step ends it as
///   interrupted. Tools without result when the next prompt arrives become interrupted.
/// - Lines that are not JSON step records are skipped and counted in one warning notice (`decode:transcript`) with the
///   first reason, since the chat then misses content. Steps of an unknown type are skipped and counted in the warning
///   notice `decode:transcript-steps`, which names the types.
struct TranscriptParser: Sendable {
    private(set) var items: [ConversationItem] = []
    private var index: [String: Int] = [:]
    /// Tool item ids waiting for their `GENERIC` result, in call order.
    private var pending: [String] = []
    private var unreadableLines = 0
    private var firstUnreadable: String?
    private var unknownSteps = 0
    private var unknownTypes: [String] = []

    static func toolItemID(step: Int) -> String { "tool-\(step)" }
    static let unreadableNoticeID = "decode:transcript"
    static let unknownStepsNoticeID = "decode:transcript-steps"

    mutating func consume(_ lines: [Data]) -> [ConversationItem] {
        var changed: [String] = []
        for line in lines {
            let step: JSONValue
            do {
                step = try JSONValue.parse(line)
            } catch {
                changed.append(unreadable("invalid JSON: \(String(decoding: line.prefix(120), as: UTF8.self))"))
                continue
            }
            guard let number = step["step_index"]?.intValue else {
                changed.append(unreadable("a record without step_index"))
                continue
            }
            changed += apply(step, number: number)
        }
        var seen = Set<String>()
        return changed.filter { seen.insert($0).inserted }.compactMap { id in index[id].map { items[$0] } }
    }

    private mutating func apply(_ step: JSONValue, number: Int) -> [String] {
        let time = step["created_at"]?.stringValue.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        let status = step["status"]?.stringValue
        switch step["type"]?.stringValue {
        case "USER_INPUT":
            var ids = finishPending(as: .interrupted)
            guard let text = Self.promptText(step["content"]?.stringValue ?? ""), !text.isEmpty else { return ids }
            ids.append(put(ConversationItem(
                id: "step-\(number)", timestamp: time, content: .userPrompt(UserPrompt(parts: [.typed(text)]))
            )))
            return ids
        case "PLANNER_RESPONSE":
            let model = step["model"]?.stringValue
            var ids: [String] = []
            if let thinking = step["thinking"]?.stringValue, !thinking.isEmpty {
                ids.append(put(ConversationItem(
                    id: "step-\(number)-thinking", timestamp: time, content: .reasoning(Reasoning(text: thinking)), model: model
                )))
            }
            if let text = step["content"]?.stringValue, !text.isEmpty {
                ids.append(put(ConversationItem(
                    id: "step-\(number)", timestamp: time, content: .assistantText(text), model: model
                )))
            }
            let calls = step["tool_calls"]?.arrayValue ?? []
            for (position, call) in calls.enumerated() {
                let tool = ToolCall(name: call["name"]?.stringValue ?? "tool", args: call["args"])
                let id = Self.toolItemID(step: number + 1 + position)
                if index[id] == nil { pending.append(id) }
                ids.append(put(ConversationItem(id: id, timestamp: time, content: .tool(ToolUse(
                    id: id, name: tool.name, kind: tool.kind, summary: tool.summary, input: tool.args
                )), model: model)))
            }
            if calls.isEmpty, status == "DONE" {
                ids.append(put(ConversationItem(id: "end-\(number)", timestamp: time, content: .turnEnded(TurnEnd()))))
            }
            return ids
        case "GENERIC":
            let id = index[Self.toolItemID(step: number)] != nil ? Self.toolItemID(step: number) : pending.first
            var ids: [String] = []
            if let id, let position = index[id], case var .tool(tool) = items[position].content {
                pending.removeAll { $0 == id }
                Self.complete(&tool, status: status, error: step["error"]?.stringValue, content: step["content"]?.stringValue)
                items[position].content = .tool(tool)
                ids.append(id)
            }
            if status == "CANCELED" {
                ids += finishPending(as: .interrupted)
                ids.append(put(ConversationItem(
                    id: "end-\(number)", timestamp: time, content: .turnEnded(TurnEnd(outcome: .interrupted))
                )))
            }
            return ids
        case "ERROR_MESSAGE":
            let text = step["error"]?.stringValue ?? step["content"]?.stringValue ?? "Error"
            return [put(ConversationItem(
                id: "step-\(number)", timestamp: time, content: .notice(Notice(kind: .apiError, text: text))
            ))]
        case let type:
            return [unknown(type ?? "no type")]
        }
    }

    private mutating func unknown(_ type: String) -> String {
        unknownSteps += 1
        if !unknownTypes.contains(type) { unknownTypes.append(type) }
        let steps = unknownSteps == 1 ? "1 step" : "\(unknownSteps) steps"
        let text = "This chat skips \(steps) of the Antigravity transcript that HerdrView does not know ("
            + unknownTypes.joined(separator: ", ") + "); the terminal shows them."
        return put(ConversationItem(id: Self.unknownStepsNoticeID, content: .notice(Notice(kind: .warning, text: text))))
    }

    private mutating func unreadable(_ reason: String) -> String {
        unreadableLines += 1
        if firstUnreadable == nil { firstUnreadable = reason }
        let lines = unreadableLines == 1 ? "1 line" : "\(unreadableLines) lines"
        let text = "HerdrView could not read \(lines) of the Antigravity transcript, so this chat may miss content: "
            + (firstUnreadable ?? reason)
        return put(ConversationItem(id: Self.unreadableNoticeID, content: .notice(Notice(kind: .warning, text: text))))
    }

    private mutating func put(_ item: ConversationItem) -> String {
        if let position = index[item.id] {
            items[position] = item
        } else {
            index[item.id] = items.count
            items.append(item)
        }
        return item.id
    }

    private mutating func finishPending(as status: ToolUse.Status) -> [String] {
        let ids = pending
        pending = []
        for id in ids {
            guard let position = index[id], case var .tool(tool) = items[position].content else { continue }
            tool.status = status
            items[position].content = .tool(tool)
        }
        return ids
    }

    /// Text of `<USER_REQUEST>`; without the tag the content minus metadata blocks.
    static func promptText(_ content: String) -> String? {
        if let start = content.range(of: "<USER_REQUEST>"),
           let end = content.range(of: "</USER_REQUEST>", range: start.upperBound..<content.endIndex) {
            return content[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stripped = content.replacing(/<([A-Z_]+)>[\s\S]*?<\/\1>/, with: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sets status and output from a `GENERIC` result. Its content starts with `Created At:` and `Completed At:`
    /// lines; a command result names the exit code and the output follows `Command output:`.
    static func complete(_ tool: inout ToolUse, status: String?, error: String?, content: String?) {
        var body = (content ?? "").split(separator: "\n", omittingEmptySubsequences: false)
            .drop { $0.hasPrefix("Created At:") || $0.hasPrefix("Completed At:") }
            .joined(separator: "\n")
        switch status {
        case "DONE": tool.status = .completed
        case "CANCELED": tool.status = .interrupted
        default:
            tool.status = (error ?? "").contains("denied by") ? .declined : .failed
            if body.isEmpty, let error { body = error }
        }
        if case var .command(run) = tool.kind {
            if let match = body.firstMatch(of: /Command exited with code (-?\d+)\./) { run.exitCode = Int(match.1) }
            tool.kind = .command(run)
            if let range = body.range(of: "Command output:\n") {
                body = String(body[range.upperBound...])
            }
            body = body.replacingOccurrences(of: "\r\n", with: "\n")
        }
        tool.output = body
    }
}
