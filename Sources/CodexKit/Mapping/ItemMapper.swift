import AgentKit
import Foundation
import HerdrKit

/// Maps Codex thread items to `ConversationItem`s. Pure.
///
/// Contract:
/// - Total: every item maps; unknown item types become a `ToolUse` of kind `.other` named after the type.
/// - The conversation item keeps the Codex item id.
/// - An `agentMessage` with `phase` `final_answer` is a final answer (`ConversationItem.isFinalAnswer`).
enum ItemMapper {
    static func map(_ item: WireItem) -> ConversationItem {
        let timestamp = item.startedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        return ConversationItem(id: item.id, timestamp: timestamp, content: content(item), isFinalAnswer: isFinalAnswer(item))
    }

    /// A server queue entry: its text inputs as the prompt text (parts separated by a blank line, as
    /// `UserPrompt.text`), its attachments as files.
    static func queuedPrompt(_ entry: WireQueuedSubmission) -> QueuedPrompt {
        var parts: [PromptPart] = []
        var files = 0
        let skills = Set(entry.rawInput.compactMap { $0["type"] == "skill" ? $0["name"]?.stringValue : nil })
        for input in entry.input {
            switch input {
            case let .text(text):
                let draft = skills.isEmpty ? text : SkillMentions(text, prefix: "$").replacingPrefix(with: "/", for: skills)
                parts.append(.typed(draft))
            case .image, .localImage, .audio: files += 1
            case .other: break
            }
        }
        return QueuedPrompt(id: entry.id, text: UserPrompt.joined(parts), clientID: entry.clientUserMessageId, fileCount: files)
    }

    static func isFinalAnswer(_ item: WireItem) -> Bool {
        if case .agentMessage(_, "final_answer", _) = item.body { true } else { false }
    }

    private static func inlineImage(_ url: String) -> InlineImage? {
        guard url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ",") else { return nil }
        let header = url[..<comma].dropFirst(5).split(separator: ";")
        guard header.last == "base64", let type = header.first, type.count > "image/".count,
              let data = Data(base64Encoded: String(url[url.index(after: comma)...])), !data.isEmpty else { return nil }
        return InlineImage(mediaType: String(type), data: data)
    }

    static func content(_ item: WireItem) -> ConversationItem.Content {
        switch item.body {
        case let .userMessage(clientID, content):
            var prompt = UserPrompt(parts: [], clientID: clientID)
            var pathIndices: [Int] = []
            var audio: [UserPrompt.AudioAttachment] = []
            for input in content {
                let index = prompt.imagePaths.count + prompt.images.count
                switch input {
                case let .text(text): prompt.parts.append(.typed(text))
                case let .audio(path): audio.append(.init(path: path, index: index + audio.count))
                case let .image(url) where url.hasPrefix("data:"):
                    if let image = inlineImage(url) { prompt.images.append(image) }
                case let .localImage(path), let .image(path):
                    pathIndices.append(index)
                    prompt.imagePaths.append(path)
                case .other: break
                }
            }
            if !pathIndices.isEmpty, !prompt.images.isEmpty { prompt.separateImagePathIndices = pathIndices }
            if !audio.isEmpty { prompt.audio = audio }
            if !prompt.hasAttachments, prompt.parts.count == 1, let replies = AsyncQuestions.replies(in: prompt.parts[0].text) {
                return .userPrompt(UserPrompt(parts: [], clientID: clientID, questionReplies: replies))
            }
            return .userPrompt(prompt)
        case let .agentMessage(text, _, _):
            return .assistantText(text)
        case let .reasoning(summary, content):
            return .reasoning(Reasoning(
                summary: summary.joined(separator: "\n\n"), text: content.joined(separator: "\n\n"),
                durationMilliseconds: duration(item)
            ))
        case let .plan(text):
            return .plan(text)
        case let .commandExecution(command):
            return .tool(commandTool(item.id, command))
        case let .fileChange(changes, status):
            let files = changes.map(fileChange)
            let summary = files.count == 1 ? files[0].path : "\(files.count) files"
            return .tool(ToolUse(id: item.id, name: "fileChange", kind: .edit(files), summary: summary, status: toolStatus(status)))
        case let .mcpToolCall(call):
            return .tool(ToolUse(
                id: item.id, name: "\(call.server).\(call.tool)", kind: .mcp(server: call.server, tool: call.tool),
                summary: oneLine(call.arguments), input: call.arguments, status: toolStatus(call.status),
                output: call.errorMessage ?? call.result.map(resultText)
            ))
        case let .dynamicToolCall(call):
            let name = call.namespace.map { "\($0).\(call.tool)" } ?? call.tool
            let status = call.success == false ? .failed : toolStatus(call.status)
            return .tool(ToolUse(
                id: item.id, name: name, kind: .other, summary: oneLine(call.arguments), input: call.arguments,
                status: status, output: call.output
            ))
        case let .webSearch(query, action):
            let status: ToolUse.Status = item.completedAtMs == nil ? .running : .completed
            if let url = action?["url"]?.stringValue, action?["type"]?.stringValue == "openPage" {
                return .tool(ToolUse(id: item.id, name: "webSearch", kind: .webFetch(url: url), summary: url, status: status))
            }
            return .tool(ToolUse(id: item.id, name: "webSearch", kind: .webSearch(query: query), summary: query, status: status))
        case let .collabAgentToolCall(call):
            return .tool(collabTool(item.id, call))
        case let .subAgentActivity(activity):
            return .tool(subagentTool(item.id, activity))
        case .contextCompaction:
            return .compaction(summary: nil)
        case let .imageView(path):
            return .tool(ToolUse(id: item.id, name: "imageView", kind: .read(paths: [path]), summary: path, status: .completed))
        case let .imageGeneration(status, revisedPrompt, savedPath):
            // Status values other than `completed` and `failed` (`generating`, ...) are in progress (TUI source).
            let state: ToolUse.Status = switch status {
            case "completed": .completed
            case "failed": .failed
            default: .running
            }
            return .tool(ToolUse(
                id: item.id, name: "imageGeneration", kind: .other, summary: revisedPrompt.map(firstLine) ?? savedPath ?? "",
                status: state, output: savedPath.map { "Saved to \($0)" }
            ))
        case let .reviewMode(entered, review):
            // The TUI banners `>> Code review started: <target> <<` and `<< Code review finished: <review> >>`.
            // The exit carries the whole review; its first line, shortened, fits the banner.
            let line = firstLine(review)
            let detail = line.count > 80 ? String(line.prefix(79)) + "…" : line
            let text = (entered ? "Code review started" : "Code review finished") + (detail.isEmpty ? "" : ": \(detail)")
            return .notice(Notice(kind: .review, text: text))
        case let .hookPrompt(texts):
            let text = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return .notice(Notice(kind: .info, text: "Hook prompt: " + text.joined(separator: "\n")))
        case let .sleep(durationMs):
            let seconds = durationMs.map { $0 < 1000 ? "\($0) ms" : String(format: "%.0f s", Double($0) / 1000) }
            let status: ToolUse.Status = item.completedAtMs == nil ? .running : .completed
            return .tool(ToolUse(id: item.id, name: "sleep", kind: .other, summary: seconds ?? "", status: status))
        case let .functionCallOutput(name, namespace, output):
            return .tool(ToolUse(
                id: item.id, name: namespace.map { "\($0).\(name)" } ?? name, kind: .other, summary: firstLine(output),
                status: .completed, output: output
            ))
        case let .unknown(type, raw):
            let status = raw["status"]?.stringValue.map(toolStatus) ?? (item.completedAtMs == nil ? .running : .completed)
            return .tool(ToolUse(id: item.id, name: type, kind: .other, input: raw, status: status))
        }
    }

    /// Codex `status` of command, file change, MCP and collab items.
    static func toolStatus(_ status: String) -> ToolUse.Status {
        switch status {
        case "inProgress", "pending", "running": .running
        case "failed", "errored": .failed
        case "declined": .declined
        case "interrupted", "cancelled": .interrupted
        default: .completed
        }
    }

    private static func commandTool(_ id: String, _ command: WireItem.Command) -> ToolUse {
        let actions = command.commandActions
        let kind: ToolKind
        if !actions.isEmpty, actions.allSatisfy({ $0.type == "read" }) {
            kind = .read(paths: actions.compactMap { $0.path ?? $0.name })
        } else if actions.count == 1, actions[0].type == "search" {
            kind = .search(query: actions[0].query, path: actions[0].path)
        } else if actions.count == 1, actions[0].type == "listFiles" {
            kind = .list(path: actions[0].path)
        } else {
            kind = .command(CommandRun(
                command: command.command, cwd: command.cwd, exitCode: command.exitCode,
                durationMilliseconds: command.durationMs
            ))
        }
        let summary = actions.count == 1 ? actions[0].command ?? command.command : command.command
        return ToolUse(
            id: id, name: "commandExecution", kind: kind, summary: summary, status: toolStatus(command.status),
            output: command.aggregatedOutput
        )
    }

    /// A start is the subagent card, running until `CodexSubagents` applies the state; the other kinds are one-line
    /// tools in the turn, like the TUI rows `Interacted with /root/worker_one` or `Completed /root/worker_one`.
    static func subagentTool(_ id: String, _ activity: WireSubagentActivity) -> ToolUse {
        let input: JSONValue = .object([
            "agentPath": .string(activity.path), "agentThreadId": .string(activity.threadID),
            "model": activity.model.map(JSONValue.string) ?? .null,
            "reasoningEffort": activity.effort.map(JSONValue.string) ?? .null,
        ])
        switch activity.kind {
        case .started:
            return ToolUse(
                id: id, name: "spawn_agent",
                kind: .subagent(SubagentCall(
                    description: CodexSubagents.taskName(activity.path), model: activity.model, runsInBackground: true,
                    agentID: activity.threadID
                )),
                summary: activity.path, input: input, status: .running
            )
        case .interacted:
            return ToolUse(id: id, name: "Messaged", kind: .other, summary: activity.path, input: input, status: .completed)
        case .interrupted:
            return ToolUse(id: id, name: "Interrupted", kind: .other, summary: activity.path, input: input, status: .completed)
        case .completed:
            return ToolUse(id: id, name: "Completed", kind: .other, summary: activity.path, input: input, status: .completed)
        }
    }

    private static func collabTool(_ id: String, _ call: WireItem.Collab) -> ToolUse {
        let status = toolStatus(call.status)
        guard call.tool == "spawnAgent" else {
            let targets = call.receiverThreadIDs.joined(separator: ", ")
            return ToolUse(id: id, name: "collab.\(call.tool)", kind: .other, summary: targets, status: status)
        }
        let description = call.prompt.map(firstLine)
        return ToolUse(
            id: id, name: "spawnAgent",
            kind: .subagent(SubagentCall(
                description: description, prompt: call.prompt, model: call.model, runsInBackground: true,
                agentID: call.receiverThreadIDs.first
            )),
            summary: description ?? "", status: status
        )
    }

    /// The app-server sends the content of an added or deleted file in `diff`, a unified diff only for an update
    /// (`item_builders.rs` `format_file_change_diff`).
    private static func fileChange(_ update: WireFileUpdate) -> FileChange {
        switch update.kind.type {
        case "add":
            return FileChange(path: update.path, operation: .add, patch: update.diff.map(FileChange.Patch.write) ?? .none)
        case "delete":
            return FileChange(path: update.path, operation: .delete, patch: update.diff.map(FileChange.Patch.write) ?? .none)
        default:
            return FileChange(
                path: update.path, operation: .update(movedTo: update.kind.move_path),
                patch: update.diff.map(FileChange.Patch.unifiedDiff) ?? .none
            )
        }
    }

    private static func duration(_ item: WireItem) -> Int? {
        guard let start = item.startedAtMs, let end = item.completedAtMs else { return nil }
        return Int(end - start)
    }

    /// MCP results carry `content` blocks; their text parts are the output.
    private static func resultText(_ result: JSONValue) -> String {
        let texts = result["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
        if !texts.isEmpty { return texts.joined(separator: "\n") }
        return (try? result.data()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func oneLine(_ value: JSONValue) -> String {
        guard case let .object(fields) = value, !fields.isEmpty else { return "" }
        if fields.count == 1, let text = fields.values.first?.stringValue { return firstLine(text) }
        return (try? value.data()).map { firstLine(String(decoding: $0, as: UTF8.self)) } ?? ""
    }

    static func firstLine(_ text: String) -> String {
        String(text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first ?? "")
    }
}
