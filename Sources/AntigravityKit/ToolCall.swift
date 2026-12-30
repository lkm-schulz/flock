import AgentKit
import Foundation
import HerdrKit

/// One tool call of Antigravity CLI, as the transcript (`tool_calls[]`) and the `PreToolUse` hook (`toolCall`) report
/// it. Tool names and arguments: docs `antigravity.google/docs/hooks.md`, section Matcher. The retired names
/// `view_file`, `write_to_file` and `replace_file_content` map to their kinds; their arguments are undocumented, so only
/// `Path` is read.
package struct ToolCall: Sendable, Hashable {
    var name: String
    /// Arguments, with `CommandLine` and `toolSummary` decoded when they hold a JSON string literal.
    /// `transcript.jsonl` records those as `"\"ls\""` (fixture `transcript.jsonl`); `transcript_full.jsonl` and the
    /// hook payload carry plain values (fixtures `transcript_full.jsonl`, `pretooluse-*.json`, agy 1.5.24). Content and
    /// patch arguments are never decoded, since their text is what the user reviews.
    var args: JSONValue

    package init(name: String, args: JSONValue?) {
        self.name = name
        self.args = Self.decoded(args ?? .object([:]))
    }

    static let encodedArguments: Set<String> = ["CommandLine", "toolSummary"]

    static func decoded(_ args: JSONValue) -> JSONValue {
        guard var object = args.objectValue else { return args }
        for key in encodedArguments {
            guard let text = object[key]?.stringValue, text.first == "\"",
                  let decoded = (try? JSONValue.parse(Data(text.utf8)))?.stringValue else { continue }
            object[key] = .string(decoded)
        }
        return .object(object)
    }

    private func string(_ names: String...) -> String? {
        names.lazy.compactMap { args[$0]?.stringValue }.first
    }

    var path: String? { string("Path") }
    var commandLine: String? { string("CommandLine") }

    package var kind: ToolKind {
        switch name {
        case "run_command":
            return .command(CommandRun(command: commandLine ?? ""))
        case "read_file", "view_file":
            return .read(paths: path.map { [$0] } ?? [])
        case "write_file", "write_to_file":
            let overwrite = args["Overwrite"]?.boolValue ?? false
            return .edit([FileChange(
                path: path ?? "", operation: overwrite ? .update(movedTo: nil) : .add,
                patch: string("Content").map(FileChange.Patch.write) ?? .none
            )])
        case "edit_file":
            let patch: FileChange.Patch = if let old = string("Target"), let new = string("Replacement") {
                .replace(old: old, new: new)
            } else {
                .none
            }
            return .edit([FileChange(path: path ?? "", patch: patch)])
        case "replace_file_content":
            return .edit([FileChange(path: path ?? "")])
        case "search_web":
            return .webSearch(query: string("query") ?? "")
        case "call_mcp_tool":
            return .mcp(server: string("ServerName") ?? "", tool: string("ToolName") ?? "")
        case "invoke_subagent":
            let first = args["Subagents"]?.arrayValue?.first
            return .subagent(SubagentCall(
                agentType: first?["TypeName"]?.stringValue ?? first?["Role"]?.stringValue,
                prompt: first?["Prompt"]?.stringValue
            ))
        case "ask_question":
            return .question
        case "manage_task":
            return .taskList
        default:
            if name.hasPrefix("mcp_") {
                // `mcp_<server>_<tool>`: server names may contain underscores, so the split is a best guess.
                let rest = name.dropFirst(4)
                let parts = rest.split(separator: "_", maxSplits: 1)
                return .mcp(server: String(parts.first ?? rest), tool: parts.count > 1 ? String(parts[1]) : "")
            }
            return .other
        }
    }

    /// One line for the tool row: command, path, query or summary the model gave.
    package var summary: String {
        switch kind {
        case let .command(run): return run.command
        case let .read(paths): return paths.first ?? ""
        case let .edit(changes): return changes.first?.path ?? ""
        case let .webSearch(query): return query
        case let .mcp(server, tool): return tool.isEmpty ? server : "\(server).\(tool)"
        case let .subagent(call): return call.agentType ?? ""
        default: return string("toolSummary") ?? ""
        }
    }
}
