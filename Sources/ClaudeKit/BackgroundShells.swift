import AgentKit
import Foundation
import HerdrKit

/// Derives the background shell commands of a session from its transcript. Pure.
///
/// Rules:
/// - A `Bash` call starts a background shell when its input sets `run_in_background` (Boolean or string `"true"`), or
///   when its result carries a background task id (the command outlived its timeout and moved to the background).
///   An error result ends neither: such a call is no background shell.
/// - Task id: result `backgroundTaskId`, else the id in the result text (`... in background with ID: <id>.`,
///   `... moved to the background (ID: <id>)`).
/// - A `TaskNotification` naming the call by `toolUseID`, or the task id in `taskID` or `otherTaskIDs`, ends the
///   shell: `completed`, `failed`, else `stopped`.
/// - A `TaskStop` (`task_id`) or `KillShell` (`shell_id`) call naming the task id, with a result that is no error,
///   stops the shell; Claude Code writes no notification for a stopped shell.
/// - Notifications and calls for other tasks (subagents, monitors) are ignored.
public enum BackgroundShellTracker {
    /// Background shells in call order.
    public static func shells(in transcript: Transcript) -> [BackgroundShell] {
        var shells: [BackgroundShell] = []
        var indexByCall: [String: Int] = [:]
        var stoppedTasks: Set<String> = []
        for entry in transcript.entries {
            guard case let .toolCall(call) = entry.content else { continue }
            switch call.name {
            case "Bash":
                guard let shell = shell(call, entry: entry) else { continue }
                indexByCall[call.id] = shells.count
                shells.append(shell)
            case "TaskStop", "KillShell":
                guard let result = call.result, !result.isError,
                      let task = call.input["task_id"]?.stringValue ?? call.input["shell_id"]?.stringValue else { continue }
                stoppedTasks.insert(task)
            default:
                continue
            }
        }
        for index in shells.indices where shells[index].taskID.map(stoppedTasks.contains) == true {
            shells[index].state = .stopped
        }
        for notification in transcript.taskNotifications {
            let tasks = [notification.taskID] + notification.otherTaskIDs
            let indices = notification.toolUseID.flatMap { indexByCall[$0] }.map { [$0] }
                ?? shells.indices.filter { shells[$0].taskID.map(tasks.contains) == true }
            for index in indices {
                shells[index].state = switch notification.status {
                case .completed: .completed
                case .failed: .failed
                case .killed, .stopped, nil: .stopped
                }
                shells[index].exitCode = exitCode(notification.summary)
                shells[index].outputFile = shells[index].outputFile ?? notification.outputFile
            }
        }
        return shells
    }

    /// Running background shells in call order.
    public static func running(in transcript: Transcript) -> [BackgroundShell] {
        shells(in: transcript).filter(\.isRunning)
    }

    private static func shell(_ call: ToolCall, entry: TranscriptEntry) -> BackgroundShell? {
        let flag = call.input["run_in_background"]
        let requested = flag?.boolValue ?? (flag?.stringValue == "true")
        let result = call.result
        guard result?.isError != true else { return nil }
        let taskID = result.flatMap { $0.backgroundTaskID ?? Self.taskID(in: $0.content) }
        guard requested || taskID != nil else { return nil }
        let command = call.input["command"]?.stringValue ?? ""
        return BackgroundShell(
            id: call.id, entryID: entry.id, taskID: taskID, title: BackgroundShell.title(call.input["description"]?.stringValue, command: command),
            command: command, outputFile: result.flatMap { outputFile(in: $0.content) }, started: entry.timestamp
        )
    }

    /// Id after `with ID: ` or `(ID: ` in the launch result text.
    static func taskID(in text: String) -> String? {
        for marker in ["in background with ID: ", "(ID: "] {
            guard let range = text.range(of: marker) else { continue }
            let id = text[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            if !id.isEmpty { return String(id) }
        }
        return nil
    }

    /// Path after `Output is being written to: `, without the sentence period.
    static func outputFile(in text: String) -> String? {
        guard let range = text.range(of: "Output is being written to: ") else { return nil }
        var path = text[range.upperBound...].prefix { !$0.isWhitespace }
        while path.last == "." { path = path.dropLast() }
        return path.isEmpty ? nil : String(path)
    }

    /// `N` of `exit code N` in a notification summary.
    static func exitCode(_ summary: String) -> Int? {
        guard let range = summary.range(of: "exit code ", options: .backwards) else { return nil }
        let digits = summary[range.upperBound...].prefix { $0.isNumber || $0 == "-" }
        return Int(digits)
    }
}
