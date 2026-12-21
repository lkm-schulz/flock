import AgentKit
@testable import ClaudeKit
import Foundation
import HerdrKit
import Testing

/// Transcript lines in the shapes of Claude Code 2.1.3xx background shells, trimmed and anonymised.
private enum Lines {
    static let tasks = "/private/tmp/claude-501/-Users-me-Code-app/0b1c/tasks"

    static func bash(_ uuid: String, call: String, command: String, description: String? = nil, background: String? = nil, at time: String) -> String {
        let flag = background.map { #","run_in_background":\#($0)"# } ?? ""
        let text = description.map { #","description":"\#($0)""# } ?? ""
        return #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"\#(call)","name":"Bash","input":{"command":"\#(command)"\#(text)\#(flag)}}]},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func tool(_ uuid: String, call: String, name: String, input: String, at time: String) -> String {
        #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","role":"assistant","content":[{"type":"tool_use","id":"\#(call)","name":"\#(name)","input":\#(input)}]},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    static func result(_ uuid: String, call: String, text: String, isError: Bool = false, toolUseResult: String) -> String {
        #"{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"tool_use_id":"\#(call)","type":"tool_result","is_error":\#(isError),"content":"\#(text)"}]},"uuid":"\#(uuid)","toolUseResult":\#(toolUseResult)}"#
    }

    static func launched(_ uuid: String, call: String, task: String) -> String {
        result(
            uuid, call: call,
            text: "Command running in background with ID: \(task). Output is being written to: \(tasks)/\(task).output. You will be notified when it completes \\u2014 do not poll that file or sleep while waiting.",
            toolUseResult: #"{"stdout":"","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false,"backgroundTaskId":"\#(task)"}"#
        )
    }

    static func movedToBackground(_ uuid: String, call: String, task: String) -> String {
        result(
            uuid, call: call,
            text: "Command did not complete within its 120s timeout and was moved to the background (ID: \(task)). Output is being written to: \(tasks)/\(task).output. You will be notified when it completes.",
            toolUseResult: #"{"stdout":"","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false,"backgroundTaskId":"\#(task)","timedOutAfterMs":120000}"#
        )
    }

    static func notification(_ uuid: String, task: String, call: String?, status: String, summary: String, at time: String) -> String {
        let callTag = call.map { #"\n<tool-use-id>\#($0)</tool-use-id>"# } ?? ""
        let text = #"<task-notification>\n<task-id>\#(task)</task-id>\#(callTag)\n<output-file>\#(tasks)/\#(task).output</output-file>\n<status>\#(status)</status>\n<summary>\#(summary)</summary>\n</task-notification>"#
        return #"{"type":"attachment","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"task-notification","origin":{"kind":"task-notification","producer":"session-task"},"prompt":"\#(text)"},"uuid":"\#(uuid)","timestamp":"2026-11-17T10:\#(time).000Z"}"#
    }

    /// User form written when a resumed session finds shells of the previous process without completion record.
    static func orphans(_ uuid: String, tasks: [String]) -> String {
        let ids = (tasks + ["__orphan_summary__:shell"]).map { "<task-id>\($0)</task-id>" }.joined(separator: #"\n"#)
        let text = #"<task-notification>\n\#(ids)\n<status>stopped</status>\n<summary>\#(tasks.count) background shell command tasks didn't finish before the previous session ended. Task ids: \#(tasks.joined(separator: ", ")).</summary>\n</task-notification>"#
        return #"{"type":"user","isSidechain":false,"promptSource":"system","origin":{"kind":"task-notification","producer":"session-task"},"message":{"role":"user","content":"\#(text)"},"uuid":"\#(uuid)","timestamp":"2026-11-17T11:00:00.000Z"}"#
    }

    static func transcript(_ lines: [String]) -> Transcript {
        Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) })
    }
}

@Suite struct BackgroundShellTrackerTests {
    @Test func backgroundCallRunsUntilItsNotification() throws {
        var lines = [
            Lines.bash("c1", call: "toolu_1", command: "swift test", description: "Run tests", background: #""true""#, at: "00:00"),
            Lines.launched("r1", call: "toolu_1", task: "byo8f7g6x"),
        ]
        let running = try #require(BackgroundShellTracker.running(in: Lines.transcript(lines)).first)
        #expect(running.id == "toolu_1")
        #expect(running.entryID == "c1-0")
        #expect(running.taskID == "byo8f7g6x")
        #expect(running.title == "Run tests")
        #expect(running.command == "swift test")
        #expect(running.outputFile == "\(Lines.tasks)/byo8f7g6x.output")
        #expect(running.elapsedMilliseconds(at: try #require(running.started).addingTimeInterval(65)) == 65_000)

        lines.append(Lines.notification(
            "n1", task: "byo8f7g6x", call: "toolu_1", status: "completed",
            summary: #"Background command &quot;swift test 2&gt;&amp;1 | tail; echo exit code 9&quot; completed (exit code 0)"#, at: "01:00"
        ))
        let transcript = Lines.transcript(lines)
        #expect(BackgroundShellTracker.running(in: transcript).isEmpty)
        let finished = try #require(BackgroundShellTracker.shells(in: transcript).first)
        #expect(finished.state == .completed)
        #expect(finished.exitCode == 0)
    }

    @Test func pendingCallRunsAndBooleanFlagCounts() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "cd /repo && npm run dev", background: "true", at: "00:00"),
            Lines.bash("c2", call: "toolu_2", command: "ls", background: "false", at: "00:01"),
            Lines.bash("c3", call: "toolu_3", command: "make", at: "00:02"),
        ])
        let shells = BackgroundShellTracker.running(in: transcript)
        #expect(shells.map(\.id) == ["toolu_1"])
        #expect(shells.first?.title == "npm run dev")
        #expect(shells.first?.taskID == nil)
    }

    @Test func taskIDPrefersMetadataAndFallsBackToTimeoutText() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "make", at: "00:00"),
            Lines.result("r1", call: "toolu_1", text: "Moved to the background (ID: from-text).", toolUseResult: "{}"),
            Lines.bash("c2", call: "toolu_2", command: "make test", at: "02:01"),
            Lines.result("r2", call: "toolu_2", text: "Moved to the background (ID: stale).",
                         toolUseResult: #"{"backgroundTaskId":"from-metadata"}"#),
        ])
        #expect(BackgroundShellTracker.running(in: transcript).map(\.taskID) == ["from-text", "from-metadata"])
    }

    @Test func commandMovedToBackgroundAfterTimeoutRuns() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "gh pr checks 12 --watch", at: "00:00"),
            Lines.movedToBackground("r1", call: "toolu_1", task: "bk4o9hffk"),
            Lines.bash("c2", call: "toolu_2", command: "ls", at: "02:01"),
            Lines.result("r2", call: "toolu_2", text: "README.md", toolUseResult: #"{"stdout":"README.md","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false}"#),
        ])
        let shells = BackgroundShellTracker.running(in: transcript)
        #expect(shells.map(\.taskID) == ["bk4o9hffk"])
        #expect(shells.first?.outputFile == "\(Lines.tasks)/bk4o9hffk.output")
    }

    @Test func failedNotificationWithoutToolUseIDMatchesTaskID() throws {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "false", background: #""true""#, at: "00:00"),
            Lines.launched("r1", call: "toolu_1", task: "b7t32es69"),
            Lines.notification(
                "n1", task: "b7t32es69", call: nil, status: "failed",
                summary: #"Background command &quot;false&quot; failed with exit code 143"#, at: "00:30"
            ),
        ])
        let shell = try #require(BackgroundShellTracker.shells(in: transcript).first)
        #expect(shell.state == .failed)
        #expect(shell.exitCode == 143)
    }

    @Test func taskStopEndsShellOnlyOnceConfirmed() {
        var lines = [
            Lines.bash("c1", call: "toolu_1", command: "just stack", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", task: "bptbiy9cn"),
            Lines.tool("c2", call: "toolu_2", name: "TaskStop", input: #"{"task_id":"bptbiy9cn"}"#, at: "05:00"),
        ]
        #expect(BackgroundShellTracker.running(in: Lines.transcript(lines)).count == 1)
        lines.append(Lines.result(
            "r2", call: "toolu_2", text: #"{\"message\":\"Successfully stopped task: bptbiy9cn (just stack)\",\"task_id\":\"bptbiy9cn\",\"task_type\":\"local_bash\",\"command\":\"just stack\"}"#,
            toolUseResult: #"{"message":"Successfully stopped task: bptbiy9cn (just stack)","task_id":"bptbiy9cn","task_type":"local_bash","command":"just stack"}"#
        ))
        let transcript = Lines.transcript(lines)
        #expect(BackgroundShellTracker.running(in: transcript).isEmpty)
        #expect(BackgroundShellTracker.shells(in: transcript).map(\.state) == [.stopped])
    }

    @Test func killShellAndFailedStopCalls() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "sleep 100", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", task: "bshell1"),
            Lines.bash("c2", call: "toolu_2", command: "sleep 200", background: "true", at: "00:01"),
            Lines.launched("r2", call: "toolu_2", task: "bshell2"),
            Lines.tool("c3", call: "toolu_3", name: "KillShell", input: #"{"shell_id":"bshell1"}"#, at: "00:02"),
            Lines.result("r3", call: "toolu_3", text: "Killed", toolUseResult: #"{"message":"Killed"}"#),
            Lines.tool("c4", call: "toolu_4", name: "TaskStop", input: #"{"task_id":"bshell2"}"#, at: "00:03"),
            Lines.result("r4", call: "toolu_4", text: "No task found", isError: true, toolUseResult: #""Error""#),
        ])
        #expect(BackgroundShellTracker.running(in: transcript).map(\.taskID) == ["bshell2"])
    }

    @Test func orphanNotificationStopsEveryNamedTask() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "a", background: "true", at: "00:00"),
            Lines.launched("r1", call: "toolu_1", task: "bfkim7goh"),
            Lines.bash("c2", call: "toolu_2", command: "b", background: "true", at: "00:01"),
            Lines.launched("r2", call: "toolu_2", task: "b73uvnnk4"),
            Lines.orphans("n1", tasks: ["bfkim7goh", "b73uvnnk4"]),
        ])
        #expect(transcript.taskNotifications.first?.otherTaskIDs == ["b73uvnnk4"])
        #expect(BackgroundShellTracker.running(in: transcript).isEmpty)
        #expect(BackgroundShellTracker.shells(in: transcript).map(\.state) == [.stopped, .stopped])
    }

    @Test func errorResultAndAgentNotificationsAreIgnored() {
        let transcript = Lines.transcript([
            Lines.bash("c1", call: "toolu_1", command: "x", background: "true", at: "00:00"),
            Lines.result("r1", call: "toolu_1", text: "Permission denied", isError: true, toolUseResult: #""Error""#),
            Lines.bash("c2", call: "toolu_2", command: "y", background: "true", at: "00:01"),
            Lines.launched("r2", call: "toolu_2", task: "bkeep"),
            Lines.notification("n1", task: "a01", call: "toolu_9", status: "completed", summary: "Agent &quot;A&quot; finished", at: "00:02"),
        ])
        #expect(BackgroundShellTracker.shells(in: transcript).map(\.taskID) == ["bkeep"])
        #expect(BackgroundShellTracker.running(in: transcript).count == 1)
    }

    @Test func titleTruncatesLongCommands() {
        let title = BackgroundShell.title(nil, command: String(repeating: "a", count: 200))
        #expect(title.count == BackgroundShell.titleLength)
        #expect(title.hasSuffix("…"))
        #expect(BackgroundShell.title("  ", command: "make") == "make")
    }
}
