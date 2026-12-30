import AgentKit
import AppKit
import ClaudeKit
import enum FlockKit.Provider
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TerminalKit
import TestSupport
import ThemeKit

/// Screenshots of `ChatView`, Settings › Statusline and Settings › Appearance with fake services: laptop and large-display window sizes, light and dark.
@MainActor
enum Shots {
    static let sizes: [(name: String, size: CGSize)] = [
        ("laptop", CGSize(width: 1440, height: 900)), ("large", CGSize(width: 2560, height: 1440)),
    ]

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scenes: [(name: String, request: HookRequest?)] = [
            ("permission", SampleChat.permission), ("question", SampleChat.question), ("plan", SampleChat.plan),
        ]
        for scene in scenes {
            for (sizeName, size) in sizes where scene.name == "permission" || sizeName == "laptop" {
                for dark in [false, true] {
                    let services = SampleChat.services(request: scene.request, theme: dark ? .vesper : .system)
                    services.start()
                    let url = directory.appending(path: "\(scene.name)-\(sizeName)-\(dark ? "dark" : "light").png")
                    Snapshot.write(
                        ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                        settle: .milliseconds(1500)
                    )
                    print(url.path)
                }
            }
        }
        // New session with an empty transcript: the greeting shows centered.
        for (sizeName, size) in sizes {
            for dark in [false, true] {
                let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, records: [], idle: true)
                services.start()
                let url = directory.appending(path: "empty-\(sizeName)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                    settle: .milliseconds(1500)
                )
                print(url.path)
            }
        }
        // Compaction in progress after the last turn (agent working).
        for (sizeName, size) in sizes {
            for dark in [false, true] {
                let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, compacting: Compacting(trigger: .manual, started: Date()))
                services.start()
                let url = directory.appending(path: "compacting-\(sizeName)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                    settle: .milliseconds(1500)
                )
                print(url.path)
            }
        }
        // Chat styles: bubbles on and off, narrow and wide reading width.
        let defaults = UserDefaults.standard
        for (bubbles, width) in [(true, ChatWidth.narrow), (true, .wide), (false, .narrow), (false, .wide)] {
            defaults.set(bubbles, forKey: PreferenceKey.chatBubbles)
            defaults.set(width.rawValue, forKey: PreferenceKey.chatWidth)
            for (sizeName, size) in sizes where sizeName == "laptop" || (bubbles && width == .wide) {
                for dark in [false, true] {
                    let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
                    services.start()
                    let name = "style-\(bubbles ? "bubbles" : "plain")-\(width.rawValue)-\(sizeName)-\(dark ? "dark" : "light")"
                    let url = directory.appending(path: "\(name).png")
                    Snapshot.write(
                        ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                        settle: .milliseconds(1500)
                    )
                    print(url.path)
                }
            }
        }
        defaults.removeObject(forKey: PreferenceKey.chatBubbles)
        defaults.removeObject(forKey: PreferenceKey.chatWidth)
        // Short window scrolled away from the bottom, so the transcript runs under the prompt bar and its scroll edge effect.
        for dark in [false, true] {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            services.start()
            let url = directory.appending(path: "scrolled-short-\(dark ? "dark" : "light").png")
            Snapshot.write(
                ChatView(pane: SampleChat.pane).environment(services), size: CGSize(width: 1440, height: 640), dark: dark, to: url,
                settle: .milliseconds(1500), prepare: { scrollUp($0) }
            )
            print(url.path)
        }
        // Scrolled away and back to the end by the user: Jump to Latest hides.
        for dark in [false, true] {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            services.start()
            let url = directory.appending(path: "scrolled-back-\(dark ? "dark" : "light").png")
            Snapshot.write(
                ChatView(pane: SampleChat.pane).environment(services), size: CGSize(width: 1440, height: 640), dark: dark, to: url,
                settle: .milliseconds(1500), prepare: { host in scrollUp(host); scrollUp(host, by: -100_000) }
            )
            print(url.path)
        }
        SubagentShots.run(directory: directory)
        PlaceholderShots.run(directory: directory)
        DockShots.run(directory: directory)
        for dark in [false, true] {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            services.start()
            let url = directory.appending(path: "settings-statusline-\(dark ? "dark" : "light").png")
            Snapshot.write(
                StatuslineSettings().environment(services), size: CGSize(width: 640, height: 900), dark: dark, to: url
            )
            print(url.path)
        }
        // Appearance with a preset and inline code coloring on and off: the toggle keeps the preset name.
        for dark in [false, true] {
            for colored in [false, true] {
                var theme = ThemeKit.Theme.fjord
                theme.colorInlineCode = colored
                let services = SampleChat.services(request: nil, theme: theme)
                services.start()
                let url = directory.appending(path: "settings-appearance-\(colored ? "on" : "off")-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    AppearanceSettings().environment(services), size: CGSize(width: 640, height: 1800), dark: dark, to: url,
                    settle: .milliseconds(800)
                )
                print(url.path)
            }
        }
    }

    /// Scrolls the tallest scroll view up by `points` (negative scrolls down), by default half its visible height.
    private static func scrollUp(_ host: NSView, by points: Int32? = nil) {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        guard let scroll = scrollViews(host).max(by: { $0.documentView?.frame.height ?? 0 < $1.documentView?.frame.height ?? 0 })
        else { return print("no scroll view to scroll") }
        // A wheel event handed to the view, never posted to the system: the chat treats only user scrolling as leaving
        // the bottom, so moving the clip view directly snaps back.
        let delta = points ?? Int32(scroll.contentView.bounds.height / 2)
        guard let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cgEvent)
        else { return print("cannot create scroll event") }
        scroll.scrollWheel(with: event)
    }
}

/// Fake conversation covering every transcript row kind.
@MainActor
enum SampleChat {
    static let pane = PaneID(rawValue: "w1:p2")
    static let session = Fixtures.claudeSession
    static let agentSession = AgentSessionID(kind: .claude, value: session.rawValue)

    /// Content of one subagent; without `records` its conversation has not arrived.
    struct SubagentContent {
        var records: [TranscriptRecord]?
        var progress: SubagentProgress?
    }

    /// Services over one in-memory Claude Code session. `subagents` holds their content by the id of the starting call.
    static func services(
        request: HookRequest?, theme: ThemeKit.Theme, records: [TranscriptRecord]? = nil,
        subagents: [String: SubagentContent] = [:], compacting: Compacting? = nil, status: StatusSnapshot? = nil,
        idle: Bool = false, snapshot: SessionSnapshot? = nil, terminals: any TerminalFeedFactory = FakeTerminalFeedFactory()
    ) -> AppServices {
        let session = agent(
            records: records ?? self.records, status: status ?? self.status, request: request, subagents: subagents,
            compacting: compacting
        )
        return services(
            session: session, theme: theme, snapshot: snapshot ?? (idle ? idleSnapshot : Fixtures.snapshot), terminals: terminals
        )
    }

    static func services(
        session: FakeAgentSession, theme: ThemeKit.Theme, snapshot: SessionSnapshot,
        terminals: any TerminalFeedFactory = FakeTerminalFeedFactory()
    ) -> AppServices {
        let name = Provider.agents.first { $0.kind == session.id.kind }?.name ?? "Agent"
        return AppServices(
            session: FakeHerdrSessionStore(snapshot: snapshot), commands: FakeHerdrCommands(),
            agents: AgentRegistry([FakeAgentIntegration(kind: session.id.kind, displayName: name, sessions: [session])]),
            keymaps: FakeKeymapSource(), terminals: terminals, themes: InMemoryThemeStore(theme: theme),
            statuslines: InMemoryStatuslineStore(), markdown: TextKitMarkdownRenderer(), channel: .dev
        )
    }

    /// Claude Code session of a transcript with `records`, mapped as the Claude runtime of Flock maps it.
    static func agent(
        records: [TranscriptRecord], status: StatusSnapshot, request: HookRequest? = nil,
        subagents: [String: SubagentContent] = [:], compacting: Compacting? = nil
    ) -> FakeAgentSession {
        let transcript = Transcript(records: records)
        let session = FakeAgentSession(
            id: agentSession, pane: pane, capabilities: Provider.claude.capabilities,
            items: ClaudeConversation.items(transcript.entries),
            status: ClaudeSettings.sessionStatus(
                status, transcriptModel: transcript.model, transcriptEffort: transcript.effort, mode: transcript.permissionMode
            ),
            requests: request.map { [ClaudeRequests.request($0)] } ?? []
        )
        session.send(.title(transcript.title))
        session.send(.subagents(SubagentTracker.subagents(in: transcript)))
        session.send(.backgroundShells(BackgroundShellTracker.shells(in: transcript)))
        session.send(.compacting(compacting))
        for (id, content) in subagents {
            session.setSubagent(
                id, items: content.records.map { ClaudeConversation.items(Transcript(records: $0).entries) }, progress: content.progress
            )
        }
        return session
    }

    /// The fixture snapshot with every agent idle.
    static var idleSnapshot: SessionSnapshot {
        let json = Fixtures.snapshotJSON.replacingOccurrences(of: #""agent_status":"working""#, with: #""agent_status":"idle""#)
        return try! JSONValue.parse(Data(json.utf8))["snapshot"]!.decode(SessionSnapshot.self)
    }

    static var status: StatusSnapshot {
        StatusSnapshot(
            sessionID: session, modelDisplayName: "Opus 5.5", effort: .high, contextUsedPercentage: 72,
            contextWindowSize: 1_000_000, costUSD: 3.42, durationMilliseconds: 2_710_000, linesAdded: 214,
            linesRemoved: 37, fiveHourLimit: RateLimitWindow(usedPercentage: 82, resetsAt: Date().addingTimeInterval(7200)),
            git: GitStatus(branch: "feat/chat", ahead: 2, hasUnstaged: true, hasUntracked: true),
            contextTokens: 720_000, promptCache: PromptCache(expiresAt: Date().addingTimeInterval(212))
        )
    }

    static var records: [TranscriptRecord] {
        var records: [TranscriptRecord] = [.permissionMode(.acceptEdits), .modelUsed(model: "claude-opus-5-5", effort: .high)]
        func entry(_ id: String, _ content: TranscriptEntry.Content) { records.append(.entry(TranscriptEntry(id: id, content: content))) }
        entry("u1", .userPrompt(UserPrompt(text: "The transcript parser drops tool results that arrive before their call. Can you fix it and add a test?")))
        entry("t1", .thinking(durationMilliseconds: 4200))
        entry("a1", .assistantText("I'll look at how `Transcript.apply` pairs results with calls first."))
        entry("c1", .toolCall(ToolCall(
            id: "c1", name: "Grep", input: ["pattern": "pendingResults", "path": "Sources"], summary: "pendingResults in Sources",
            result: ToolResult(content: "Sources/ClaudeKit/TranscriptModel.swift:118")
        )))
        entry("c2", .toolCall(ToolCall(
            id: "c2", name: "Read", input: ["file_path": "/tmp/demo/Sources/ClaudeKit/TranscriptModel.swift"],
            summary: "Sources/ClaudeKit/TranscriptModel.swift", result: ToolResult(content: "…")
        )))
        entry("c3", .toolCall(ToolCall(
            id: "c3", name: "Edit",
            input: [
                "file_path": "/tmp/demo/Sources/ClaudeKit/TranscriptModel.swift",
                "old_string": "            if let index = indexByID[entry.id] {\n                entries[index] = entry\n            } else {",
                "new_string": "            if let index = indexByID[entry.id] {\n                // Keep a result paired earlier.\n                entries[index] = merged(entry, into: entries[index])\n            } else {",
            ],
            summary: "Sources/ClaudeKit/TranscriptModel.swift", result: ToolResult(content: "The file was updated.")
        )))
        entry("c4", .toolCall(ToolCall(
            id: "c4", name: "Bash", input: ["command": "swift test --filter TranscriptTests"], summary: "swift test --filter TranscriptTests",
            result: ToolResult(content: "error: no tests matched filter \"TranscriptTests\"", isError: true)
        )))
        entry("c5", .toolCall(ToolCall(
            id: "c5", name: "Task", input: ["subagent_type": "reviewer"], summary: "Review the pairing fix",
            result: ToolResult(content: "No findings. The merge keeps `result` when a call is re-parsed; the new test covers out-of-order results."),
            subagent: SubagentInvocation(agentType: "reviewer", description: "Review the pairing fix", prompt: "Review the diff for correctness.")
        )))
        entry("n1", .notice(Notice(kind: .interrupted, text: "Interrupted by user")))
        entry("n2", .notice(Notice(kind: .apiError, text: "API Error: 529 Overloaded. Retrying in 4 seconds.")))
        entry("x1", .compactBoundary(summary: "Fixed out-of-order tool results in `Transcript.apply`; tests pass."))
        entry("a2", .assistantText(#"""
        Fixed. Results that arrive before their call are kept and attached when the call appears.

        | Case | Before | After |
        |:--|:--:|--:|
        | Result after call | paired | paired |
        | Result before call | **dropped** | paired |

        ```swift
        if case var .toolCall(call) = entry.content, let result = pendingResults.removeValue(forKey: call.id) {
            call.result = result
        }
        ```

        The cost stays $O(1)$ per record.
        """#))
        entry("e1", .turnEnded(durationMilliseconds: 48_000))
        entry("u3", .userPrompt(UserPrompt(text: "Run the whole suite and push.")))
        entry("a3", .assistantText("Running the suite first."))
        for (id, command) in [("b1", "cd /tmp/demo && swift build"), ("b2", "TEST_ENV=1 swift test"), ("b3", "git status --short"),
                              ("b4", "git push origin feat/chat")] {
            entry(id, .toolCall(ToolCall(
                id: id, name: "Bash", input: ["command": .string(command)], summary: command, result: ToolResult(content: "ok")
            )))
        }
        entry("a4", .assistantText("All 57 tests pass and `feat/chat` is pushed."))
        entry("e2", .turnEnded(durationMilliseconds: 33_000))
        // Order of a `/compact` run: boundary with summary, then the command (research `claude-code.md` Queued Prompts).
        entry("x2", .compactBoundary(summary: "Suite green; `feat/chat` pushed."))
        entry("u2", .slashCommand(name: "/compact", arguments: ""))
        entry("c6", .toolCall(ToolCall(id: "c6", name: "Bash", input: ["command": "swift build"], summary: "swift build")))
        return records
    }

    static var permission: HookRequest {
        HookRequest(
            id: "r1", sessionID: session, created: Date(),
            kind: .permission(tool: "Bash", summary: "git push origin feat/chat", input: ["command": "git push origin feat/chat"]),
            permissionSuggestions: [
                ["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "git push:*"]], "behavior": "allow",
                 "destination": "localSettings"],
            ]
        )
    }

    static var question: HookRequest {
        HookRequest(id: "r2", sessionID: session, created: Date(), kind: .question([
            HookRequest.Question(question: "Which renderer should the chat use?", header: "Renderer", options: [
                .init(label: "Native", description: "Foundation parser, SwiftUI Text"),
                .init(label: "MarkdownUI", description: "Current dependency"),
            ]),
            HookRequest.Question(question: "Which checks should run?", header: "Checks", options: [
                .init(label: "Unit tests"), .init(label: "Benchmark"), .init(label: "Screenshots"),
            ], multiSelect: true),
        ], input: .object([:])))
    }

    static var plan: HookRequest {
        HookRequest(id: "r3", sessionID: session, created: Date(), kind: .plan(#"""
        ## Plan

        1. Keep pending results in `Transcript`.
        2. Attach them when the call arrives.
        3. Add a test with a result before its call.
        """#, input: .object([:])))
    }
}
