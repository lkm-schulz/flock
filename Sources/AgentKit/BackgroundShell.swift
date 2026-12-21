import Foundation

/// One shell command of a session that runs in the background (Claude Code: derived from its `Bash` call by
/// `BackgroundShellTracker`; Codex: a unified-exec command that outlived its turn, `BackgroundTerminals`).
public struct BackgroundShell: Identifiable, Sendable, Hashable, Codable {
    public enum State: Sendable, Hashable, Codable {
        case running, completed, failed
        /// Stopped by the agent or the user, or orphaned when the previous agent process ended.
        case stopped
    }

    /// Id of the starting tool (`ToolUse.id`).
    public var id: String
    /// Id of the conversation item holding the starting tool (scroll target).
    public var entryID: String
    /// Background task id (`CommandRun.backgroundTaskID`; Codex: the unified-exec process id); nil until the agent
    /// reports it.
    public var taskID: String?
    /// Description of the command, else the command without setup prefixes (`ShellCommandText.short`), shortened.
    public var title: String
    public var command: String
    /// File the agent writes the output to, when known.
    public var outputFile: String?
    public var state: State
    /// Start of the command.
    public var started: Date?
    /// Exit code once the command ended, when known.
    public var exitCode: Int?

    public var isRunning: Bool { state == .running }

    /// Maximum title length; longer titles end in `…`.
    public static let titleLength = 80

    /// `description` when not blank, else the command without setup prefixes (`ShellCommandText.short`); shortened to
    /// `titleLength`.
    public static func title(_ description: String?, command: String) -> String {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = trimmed.isEmpty ? ShellCommandText.short(command) : trimmed
        return text.count > titleLength ? text.prefix(titleLength - 1).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    public init(
        id: String, entryID: String, taskID: String? = nil, title: String, command: String = "", outputFile: String? = nil,
        state: State = .running, started: Date? = nil, exitCode: Int? = nil
    ) {
        self.id = id
        self.entryID = entryID
        self.taskID = taskID
        self.title = title
        self.command = command
        self.outputFile = outputFile
        self.state = state
        self.started = started
        self.exitCode = exitCode
    }

    /// Milliseconds since the start at `now`; nil without a start.
    public func elapsedMilliseconds(at now: Date) -> Int? {
        started.map { max(0, Int(now.timeIntervalSince($0) * 1000)) }
    }
}
