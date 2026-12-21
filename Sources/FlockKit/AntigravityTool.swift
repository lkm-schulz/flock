import AgentKit
import AntigravityKit
import Foundation
import HerdrKit

enum AntigravityTool {
    static func map(_ data: JSONValue, previous: ToolUse? = nil) -> ToolUse {
        let id = data["toolCallId"]?.stringValue ?? previous?.id ?? UUID().uuidString
        let title = data["title"]?.stringValue ?? previous?.name ?? "Tool"
        let input = data["rawInput"] ?? previous?.input ?? [:]
        let call = ToolCall(name: title, args: input)
        var kind = call.kind
        var summary = call.summary
        if case .other = kind { kind = previous?.kind ?? .other }
        let paths = data["locations"]?.arrayValue?.compactMap { $0["path"]?.stringValue } ?? []
        switch data["kind"]?.stringValue {
        case "execute":
            if let command = input["CommandLine"]?.stringValue ?? input["command"]?.stringValue {
                kind = .command(CommandRun(command: command, cwd: input["cwd"]?.stringValue))
                summary = command
            }
        case "read" where !paths.isEmpty:
            kind = .read(paths: paths)
            summary = paths.joined(separator: ", ")
        case "search":
            kind = .search(query: input["query"]?.stringValue, path: paths.first)
        default: break
        }
        var edits: [FileChange] = []
        var output: [String] = []
        for content in data["content"]?.arrayValue ?? [] {
            if let text = content["content"]?["text"]?.stringValue { output.append(text) }
            if content["type"]?.stringValue == "diff", let path = content["path"]?.stringValue,
               let new = content["newText"]?.stringValue {
                if let old = content["oldText"]?.stringValue {
                    edits.append(FileChange(path: path, patch: .replace(old: old, new: new)))
                } else {
                    edits.append(FileChange(path: path, operation: .add, patch: .write(new)))
                }
            }
        }
        if !edits.isEmpty {
            kind = .edit(edits)
            summary = edits.map(\.path).joined(separator: ", ")
        }
        let status: ToolUse.Status = switch data["status"]?.stringValue {
        case "failed": .failed
        case "completed": .completed
        default: previous?.status ?? .running
        }
        return ToolUse(
            id: id, name: title, kind: kind, summary: summary.isEmpty ? previous?.summary ?? title : summary,
            input: input, status: status,
            output: output.isEmpty ? data["rawOutput"]?.stringValue ?? previous?.output : output.joined(separator: "\n")
        )
    }

    static func approval(_ tool: ToolUse, options: [ApprovalOption]) -> Approval {
        let subject: Approval.Subject = switch tool.kind {
        case .command(let command): .command(command)
        case .edit(let changes): .fileChange(changes)
        default: .tool(name: tool.name, kind: tool.kind, summary: tool.summary, input: tool.input)
        }
        return Approval(subject: subject, options: options)
    }
}
