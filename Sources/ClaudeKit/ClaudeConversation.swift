import AgentKit
import Foundation
import HerdrKit

/// Maps Claude Code transcript entries onto `ConversationItem`s. Pure.
///
/// Contract:
/// - One item per entry, in entry order, with the entry id, timestamp and model. Item indices therefore equal entry
///   indices, which `Subagent.changedAt` counts.
/// - Tool calls map by name (table in `docs/architecture.md`, section Agent Integrations): status `running` without
///   result, `failed` with an error result, else `completed`; the output is the result text.
/// - Slash command names lose their leading slash (`SlashCommand.name`).
/// - A `Task` or `Agent` call with a subagent invocation maps to `subagent`, whatever else holds.
public enum ClaudeConversation {
    public static func items(_ entries: [TranscriptEntry]) -> [ConversationItem] {
        var items = entries.map(item)
        // Saved sessions from Claude Code in print mode often omit turn_duration.
        var reply: Int?
        for index in entries.indices {
            if case .assistantText = entries[index].content { reply = index }
            guard !entries[index].belongsToResponse else { continue }
            if case .turnEnded = entries[index].content {
                items[index] = item(at: index, in: entries)
            } else if let reply {
                items[reply].usage = ClaudeUsage.total(in: entries[..<index])
            }
            reply = nil
        }
        if let reply { items[reply].usage = ClaudeUsage.total(in: entries[...]) }
        return items
    }

    package static func item(at index: Int, in entries: [TranscriptEntry]) -> ConversationItem {
        var result = item(entries[index])
        if case .turnEnded(var end) = result.content {
            end.usage = ClaudeUsage.total(in: entries[..<index])
            result.content = .turnEnded(end)
        }
        return result
    }

    public static func item(_ entry: TranscriptEntry) -> ConversationItem {
        ConversationItem(id: entry.id, timestamp: entry.timestamp, content: content(entry.content), model: entry.model)
    }

    static func content(_ content: TranscriptEntry.Content) -> ConversationItem.Content {
        switch content {
        case let .userPrompt(prompt): .userPrompt(prompt)
        // The transcript records the name with its slash.
        case let .slashCommand(name, arguments):
            .slashCommand(SlashCommand(name.hasPrefix("/") ? String(name.dropFirst()) : name, arguments: arguments))
        case let .commandOutput(text): .commandOutput(text)
        case let .assistantText(text): .assistantText(text)
        case let .thinking(duration): .reasoning(Reasoning(durationMilliseconds: duration))
        case let .toolCall(call): .tool(tool(call))
        case let .compactBoundary(summary): .compaction(summary: summary)
        case let .turnEnded(duration, pending):
            .turnEnded(TurnEnd(outcome: .completed, durationMilliseconds: duration, pendingBackgroundAgents: pending))
        case let .notice(notice): .notice(notice)
        }
    }

    public static func tool(_ call: ToolCall) -> ToolUse {
        let status: ToolUse.Status = switch call.result {
        case nil: .running
        case let result? where result.isError: .failed
        default: .completed
        }
        return ToolUse(
            id: call.id, name: call.name, kind: kind(call), summary: call.summary, input: call.input, status: status,
            output: call.result?.content
        )
    }

    static func kind(_ call: ToolCall) -> ToolKind {
        let input = call.input
        func string(_ key: String) -> String? { input[key]?.stringValue }
        if let subagent = call.subagent {
            return .subagent(SubagentCall(
                agentType: subagent.agentType, description: subagent.description, prompt: subagent.prompt,
                model: string("model"), runsInBackground: subagent.runsInBackground, agentID: call.result?.subagentID,
                usage: call.result?.subagentUsage
            ))
        }
        switch call.name {
        case "Bash":
            let flag = input["run_in_background"]
            return .command(CommandRun(
                command: string("command") ?? "",
                runsInBackground: flag?.boolValue ?? (flag?.stringValue == "true"),
                backgroundTaskID: call.result?.backgroundTaskID
            ))
        case "Read":
            return .read(paths: string("file_path").map { [$0] } ?? [])
        case "Grep":
            return .search(query: string("pattern"), path: string("path"))
        case "Glob", "LS":
            return .list(path: string("path"))
        case "Edit":
            return .edit([FileChange(
                path: string("file_path") ?? "",
                patch: .replace(old: string("old_string") ?? "", new: string("new_string") ?? "")
            )])
        case "MultiEdit":
            let path = string("file_path") ?? ""
            let edits = input["edits"]?.arrayValue ?? []
            // An empty edit list still names the file, as the batch line shows it.
            guard !edits.isEmpty else { return .edit([FileChange(path: path)]) }
            return .edit(edits.map { edit in
                FileChange(
                    path: path,
                    patch: .replace(old: edit["old_string"]?.stringValue ?? "", new: edit["new_string"]?.stringValue ?? "")
                )
            })
        case "Write":
            return .edit([FileChange(path: string("file_path") ?? "", patch: .write(string("content") ?? ""))])
        case "NotebookEdit":
            return .edit([FileChange(path: string("notebook_path") ?? "", patch: .notebookCell(string("new_source") ?? ""))])
        case "WebFetch":
            return .webFetch(url: string("url") ?? "")
        case "WebSearch":
            return .webSearch(query: string("query") ?? "")
        case "AskUserQuestion":
            return .question
        case "ExitPlanMode":
            return .plan
        case "TodoWrite":
            return .taskList
        case "Skill":
            return .skill(name: string("skill"))
        case "BashOutput", "KillShell":
            return .backgroundShell(taskID: string("bash_id") ?? string("shell_id"))
        default:
            return mcp(call.name) ?? .other
        }
    }

    /// `mcp__<server>__<tool>`; underscores split the name as Claude Code joins it.
    static func mcp(_ name: String) -> ToolKind? {
        guard name.hasPrefix("mcp__") else { return nil }
        let parts = name.split(separator: "_", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        return .mcp(server: String(parts[1]), tool: parts.dropFirst(2).joined(separator: "_"))
    }
}
