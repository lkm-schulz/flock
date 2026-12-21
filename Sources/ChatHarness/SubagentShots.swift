import AgentKit
import AppKit
import ClaudeKit
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport

/// Screenshots of the subagent tray and the subagent transcript view: running foreground and background subagents
/// under the status line, finished ones in the status line item, a running and a finished subagent transcript, a
/// tray row opened by a click, and the main turn waiting for a background agent.
@MainActor
enum SubagentShots {
    static func run(directory: URL) {
        let laptop = CGSize(width: 1440, height: 900)
        let narrow = CGSize(width: 660, height: 700)
        let scenes: [(name: String, size: CGSize, selection: String?, prepare: ((NSView) -> Void)?)] = [
            ("subagents-laptop", laptop, nil, nil),
            ("subagent-running-laptop", laptop, "ag-impl", nil),
            ("subagent-done-laptop", laptop, "ag-research", nil),
            ("subagent-open-laptop", laptop, nil, { click(at: CGPoint(x: 360, y: 895), in: $0) }),
            ("subagents-narrow", narrow, nil, nil),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let services = SampleChat.services(
                    request: nil, theme: dark ? .vesper : .system, records: records, subagentActivity: activity
                )
                services.start()
                let url = directory.appending(path: "\(scene.name)-\(dark ? "dark" : "light").png")
                let selection = scene.selection.map { TranscriptNavigation.Selection(session: SampleChat.agentSession, subagent: $0) }
                Snapshot.write(
                    NavigableChat(selection: selection).environment(services), size: scene.size, dark: dark,
                    to: url, settle: .milliseconds(3000), prepare: scene.prepare
                )
                print(url.path)
            }
        }
        for dark in [false, true] {
            let services = SampleChat.services(
                request: nil, theme: dark ? .vesper : .system, records: waitingRecords, subagentActivity: activity
            )
            let url = directory.appending(path: "subagents-waiting-laptop-\(dark ? "dark" : "light").png")
            Snapshot.write(
                NavigableChat(selection: nil).environment(services), size: laptop, dark: dark, to: url, settle: .milliseconds(3000)
            )
            print(url.path)
        }
        for dark in [false, true] {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, records: records, subagentActivity: activity)
            let url = directory.appending(path: "subagent-tray-selected-\(dark ? "dark" : "light").png")
            Snapshot.write(
                SelectedTray(dark: dark).environment(services), size: CGSize(width: 720, height: 120), dark: dark, to: url,
                settle: .milliseconds(1500)
            )
            print(url.path)
        }
    }

    /// Tray while the transcript of the implementer shows, with the keyboard on the explorer row (Down from the prompt).
    private struct SelectedTray: View {
        let dark: Bool
        @Environment(AppServices.self) private var services

        var body: some View {
            let theme = ChatTheme(services.theme, scheme: dark ? .dark : .light, bubbles: true)
            let list = SubagentTracker.list(Transcript(records: SubagentShots.records))
            SubagentTray(
                list: list, session: services.agentSession(for: SampleChat.pane), viewing: "ag-impl", selected: list.running.last.map { .agent($0.id) },
                open: { _ in }, showMain: {}
            )
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(theme.background ?? .clear)
            .environment(\.chatTheme, theme)
        }
    }

    /// Chat whose transcript selection changes on clicks, as in a window split.
    private struct NavigableChat: View {
        @State var selection: TranscriptNavigation.Selection?

        var body: some View { ChatView(pane: SampleChat.pane, selection: $selection) }
    }

    /// Clicks the offscreen window at `point` (points from the top left of the window frame); the tray rows do not
    /// reach the accessibility tree of an offscreen hosting view, so the harness clicks where the 1440 x 900 layout
    /// puts them.
    private static func click(at point: CGPoint, in view: NSView) {
        guard let window = view.window else { return print("no window to click") }
        let location = CGPoint(x: point.x, y: window.frame.height - point.y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return print("cannot create click event") }
            window.sendEvent(event)
        }
    }

    static var activity: FakeSubagentActivitySource {
        FakeSubagentActivitySource(
            initial: [
                "ag-impl": SubagentActivity(
                    toolCount: 12, lastTool: .init(name: "Bash", summary: "swift test --filter SubagentTrackerTests"), contextTokens: 45_735
                ),
                "ag-explore": SubagentActivity(toolCount: 3, lastTool: .init(name: "Grep", summary: "agent-.*\\.meta\\.json"), contextTokens: 18_204),
            ],
            transcripts: [
                TranscriptID(session: SampleChat.session, subagent: "ag-impl"): implementerRecords(finished: false),
                TranscriptID(session: SampleChat.session, subagent: "ag-research"): implementerRecords(finished: true),
            ]
        )
    }

    /// Transcript of a subagent: its brief, tool calls and, once finished, its report.
    static func implementerRecords(finished: Bool) -> [TranscriptRecord] {
        var records: [TranscriptRecord] = []
        func entry(_ id: String, _ content: TranscriptEntry.Content) { records.append(.entry(TranscriptEntry(id: id, content: content))) }
        entry("s-u", .userPrompt(UserPrompt(
            text: "Add a compact list of subagents under the status line. Running ones show live progress; finished ones dim."
        )))
        entry("s-t1", .thinking(durationMilliseconds: 3100))
        entry("s-a1", .assistantText("I'll start with how `SubagentTracker` groups the subagents of a session."))
        entry("s-c1", .toolCall(ToolCall(
            id: "s-c1", name: "Read", input: ["file_path": "Sources/ClaudeKit/Subagents.swift"],
            summary: "Sources/ClaudeKit/Subagents.swift", result: ToolResult(content: "…")
        )))
        entry("s-c2", .toolCall(ToolCall(
            id: "s-c2", name: "Grep", input: ["pattern": "SubagentTray", "path": "Sources"], summary: "SubagentTray in Sources",
            result: ToolResult(content: "Sources/HerdrViewUI/Chat/ChatView.swift:196")
        )))
        entry("s-a2", .assistantText("The tray sits below the status bar. Next I'll run the tracker tests."))
        entry("s-c3", .toolCall(ToolCall(
            id: "s-c3", name: "Bash", input: ["command": "swift test --filter SubagentTrackerTests"],
            summary: "swift test --filter SubagentTrackerTests",
            result: finished ? ToolResult(content: "✔ Test run with 14 tests in 1 suite passed after 0.03 seconds.") : nil
        )))
        if finished {
            entry("s-a3", .assistantText("""
            Done. The tray lists **running** subagents with their latest tool, and finished ones under a count.

            | Group | Shown |
            | --- | --- |
            | Running | Live progress, elapsed time |
            | Finished | Tools, tokens, duration |
            """))
            entry("s-e", .turnEnded(durationMilliseconds: 198_500))
        }
        return records
    }

    /// Main turn ended while the implementer runs in the background; Herdr still reports the agent working.
    static var waitingRecords: [TranscriptRecord] {
        let kept = records.filter { if case let .entry(entry) = $0 { entry.id != "ag-explore" } else { true } }
        return kept + [.entry(TranscriptEntry(
            id: "e1", timestamp: Date().addingTimeInterval(-130),
            content: .turnEnded(durationMilliseconds: 290_000, pendingBackgroundAgents: 1)
        ))]
    }

    static var records: [TranscriptRecord] {
        let now = Date()
        var records: [TranscriptRecord] = [.permissionMode(.acceptEdits), .modelUsed(model: "claude-opus-5-5", effort: .high)]
        func entry(_ id: String, _ secondsAgo: TimeInterval, _ content: TranscriptEntry.Content) {
            records.append(.entry(TranscriptEntry(id: id, timestamp: now.addingTimeInterval(-secondsAgo), content: content)))
        }
        func agent(
            _ id: String, _ secondsAgo: TimeInterval, type: String, description: String, background: Bool = false,
            result: ToolResult? = nil
        ) {
            entry(id, secondsAgo, .toolCall(ToolCall(
                id: id, name: "Agent", summary: description, result: result,
                subagent: SubagentInvocation(agentType: type, description: description, prompt: "Brief for \(description).",
                                             runsInBackground: background)
            )))
        }
        func launched(_ agentID: String) -> ToolResult {
            ToolResult(content: "Async agent launched successfully.", subagentID: agentID, subagentLaunchedAsync: true)
        }
        entry("u0", 3600, .userPrompt(UserPrompt(text: "Where does Claude Code write subagent transcripts?")))
        agent("ag-old1", 3580, type: "researcher", description: "Research transcript layout", result: ToolResult(
            content: "`<session>/subagents/agent-<id>.jsonl`.", subagentID: "a01",
            subagentUsage: SubagentUsage(tokens: 48_200, toolUses: 14, durationMilliseconds: 151_000)
        ))
        agent("ag-old2", 3570, type: "Explore", description: "Find notification records", result: ToolResult(
            content: "Found in queued_command attachments.", subagentID: "a02",
            subagentUsage: SubagentUsage(tokens: 21_000, toolUses: 6, durationMilliseconds: 64_000)
        ))
        entry("e0", 3400, .turnEnded(durationMilliseconds: 200_000))
        entry("u1", 420, .userPrompt(UserPrompt(
            text: "Subagents are easy to lose track of. Show them in a list under the status line, like Claude Code does."
        )))
        entry("a1", 410, .assistantText("I'll research the transcript shapes in the background and start the tray right away."))
        agent("ag-research", 400, type: "researcher", description: "Research task notifications", background: true,
              result: launched("a11"))
        agent("ag-impl", 395, type: "implementer", description: "Subagent tray under statusline", background: true,
              result: launched("a12"))
        agent("ag-review", 380, type: "reviewer", description: "Review tracker contract", background: true,
              result: launched("a13"))
        agent("ag-fetch", 300, type: "web-fetch", description: "Read Claude Code changelog", result: ToolResult(
            content: "API Error: 529 Overloaded", isError: true
        ))
        records.append(.taskNotification(TaskNotification(
            id: "n1", taskID: "a11", toolUseID: "ag-research", status: .completed,
            summary: #"Agent "Research task notifications" finished"#,
            usage: SubagentUsage(tokens: 98_660, toolUses: 25, durationMilliseconds: 198_500), timestamp: now.addingTimeInterval(-200)
        )))
        records.append(.taskNotification(TaskNotification(
            id: "n2", taskID: "a13", toolUseID: "ag-review", status: .killed,
            summary: #"Agent "Review tracker contract" was stopped by Claude"#, timestamp: now.addingTimeInterval(-150)
        )))
        func shell(_ id: String, _ secondsAgo: TimeInterval, command: String, description: String? = nil) {
            var input: [String: JSONValue] = ["command": .string(command), "run_in_background": .string("true")]
            input["description"] = description.map(JSONValue.string)
            entry(id, secondsAgo, .toolCall(ToolCall(
                id: id, name: "Bash", input: .object(input), summary: description ?? command,
                result: ToolResult(
                    content: "Command running in background with ID: b\(id). Output is being written to: /tmp/tasks/b\(id).output.",
                    backgroundTaskID: "b\(id)"
                )
            )))
        }
        shell("sh-dev", 390, command: "npm run dev", description: "Start dev server")
        shell("sh-test", 75, command: "cd /repo && swift test --parallel")
        entry("a2", 140, .assistantText("The research is in. Next I'll check where the meta files sit."))
        agent("ag-explore", 40, type: "Explore", description: "Find subagent meta files")
        return records
    }
}
