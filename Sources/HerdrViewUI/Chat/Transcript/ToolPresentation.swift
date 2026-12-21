import AgentKit
import Foundation
import HerdrKit

/// How a tool call reads in the transcript: symbol, one-line title, and the detail shown when expanded.
enum ToolPresentation {
    enum Detail: Hashable {
        /// Line diffs, one per file change with replaced or written text.
        case diff(path: String?, [[DiffLine]])
        /// Shell command.
        case command(String)
        /// Any other input, pretty-printed JSON.
        case input(String)
        case none
    }

    enum State: Hashable {
        case running, succeeded, failed
    }

    /// Declined and interrupted tools read as failed.
    static func state(of tool: ToolUse) -> State {
        switch tool.status {
        case .running: .running
        case .completed: .succeeded
        case .failed, .declined, .interrupted: .failed
        }
    }

    static func symbol(for kind: ToolKind) -> String {
        switch kind {
        case .command, .backgroundShell: "terminal"
        case .read: "doc.text"
        case let .edit(changes):
            if changes.contains(where: \.isNotebookCell) {
                "book"
            } else if changes.contains(where: \.isWrite) {
                "square.and.pencil"
            } else {
                "pencil"
            }
        case .search, .list: "magnifyingglass"
        case .webFetch, .webSearch: "globe"
        case .subagent: "person.2"
        case .taskList: "checklist"
        case .skill: "sparkles"
        case .mcp: "puzzlepiece.extension"
        case .question, .plan, .other: "wrench.and.screwdriver"
        }
    }

    /// Latest tool of a subagent as the batch lines of the main conversation name it (`Ran swift test`,
    /// `Edited Model.swift`, `Explored Parser.swift`); the tool name and summary for other kinds and without a kind.
    static func activity(_ tool: SubagentProgress.Tool) -> String {
        let named = [displayName(tool.name), tool.summary].filter { !$0.isEmpty }.joined(separator: " ")
        switch tool.kind {
        case let kind? where kind.isCommand || kind.isRead || kind.isEdit:
            let use = ToolUse(id: "", name: tool.name, kind: kind, summary: tool.summary, status: tool.isRunning ? .running : .completed)
            let batch = ToolBatch(id: "", tools: [use])
            return batch.detail.isEmpty ? named : "\(batch.verb) \(batch.detail)"
        case .search?, .list?, .webSearch?, .webFetch?:
            return [tool.isRunning ? "Exploring" : "Explored", tool.summary].filter { !$0.isEmpty }.joined(separator: " ")
        default:
            return named
        }
    }

    /// Tool name without the `mcp__<server>__` prefix.
    static func displayName(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        let parts = name.split(separator: "_", omittingEmptySubsequences: true)
        return parts.count >= 3 ? "\(parts[1]): \(parts.dropFirst(2).joined(separator: "_"))" : name
    }

    /// Line diffs of replaced and written text; the command of a command tool; the input as JSON otherwise (a
    /// notebook cell edit included, whose new source alone does not read as a diff).
    static func detail(of tool: ToolUse) -> Detail {
        switch tool.kind {
        case let .edit(changes) where !changes.contains(where: \.isNotebookCell):
            let edits = changes.compactMap { change -> [DiffLine]? in
                switch change.patch {
                case let .replace(old, new): LineDiff.lines(old: old, new: new)
                case let .write(content): LineDiff.lines(file: content, kind: change.operation == .delete ? .deleted : .inserted)
                case let .unifiedDiff(diff): LineDiff.lines(unifiedDiff: diff)
                case .notebookCell, .none: nil
                }
            }
            let path = changes.first?.path
            return .diff(path: path?.isEmpty == false ? path : nil, edits)
        case let .command(run):
            return run.command.isEmpty ? .none : .command(run.command)
        default:
            guard case let .object(fields) = tool.input, !fields.isEmpty else { return .none }
            return .input(pretty(tool.input))
        }
    }

    /// Lines added and removed by an edit tool; nil for other tools.
    static func diffStat(of tool: ToolUse) -> (added: Int, removed: Int)? {
        guard case let .diff(_, edits) = detail(of: tool) else { return nil }
        let lines = edits.flatMap(\.self)
        return (lines.count { $0.kind == .inserted }, lines.count { $0.kind == .deleted })
    }

    private static func pretty(_ value: JSONValue) -> String {
        guard let data = try? JSONEncoder.pretty.encode(value) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

private extension FileChange {
    var isNotebookCell: Bool { if case .notebookCell = patch { true } else { false } }
    var isWrite: Bool { if case .write = patch, operation != .delete { true } else { false } }
}
