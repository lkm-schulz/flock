import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport
import ThemeKit

/// Screenshots of `ChatView` on a Codex pane, with `CodexIntegration` over an in-memory app-server that replays the
/// recorded exchanges of `Tests/CodexKitTests/Fixtures` (run from the package root): history, a command, a file change,
/// reasoning, a plan checklist, plan mode in the status bar, a command approval, a question, a pane no thread matches,
/// an async question (card, message hidden), an answered async question (message and the reply below it),
/// a TUI without the daemon (read-only chat over its rollout file), and a daemon TUI whose daemon stopped during a turn
/// while Herdr still reports it working (turn shown ended), and a pane whose daemon runs without its socket (orphaned,
/// with the restart action), a background shell running after its turn ended (`1 shell` in the status row), the same
/// for a shell started before the attach (its command item, omitted by history, inside the latest ended turn), a review
/// and subagents (one running, one finished; tool cards and tray), the conversation of the running subagent, and the
/// slash command completion with the TUI commands and a skill (`/` and `/i`), and a running turn with two prompts in the
/// server queue (`queued`).
/// Laptop and large-display sizes, light and dark.
@MainActor
enum CodexShots {
    static let thread = "01a2407e-49e2-7072-9c2b-3f832d1b4a26"
    /// Thread of `rollout-embedded.jsonl`, run by a TUI with an embedded app-server.
    static let embeddedThread = "01a24082-9a2b-73d2-90cc-8dff493f9a5e"
    /// Thread of `rollout-embedded.jsonl` recorded through the daemon, cut before its turn end.
    static let disconnectedThread = "01a24082-9a2b-73d2-90cc-8dff493f9a5f"
    static let fixtures = URL(filePath: "Tests/CodexKitTests/Fixtures")

    private enum Scene: String, CaseIterable {
        case conversation, approval, question, asyncQuestion, asyncReply, unresolved, embedded, disconnected, orphaned
        case polling, backgroundShell, listedShell, queued
        case subagents, subagentView
        case commands, skillCommands

        /// Prompt draft the scene starts with.
        var draft: String? {
            switch self {
            case .commands: "/"
            case .skillCommands: "/i"
            default: nil
            }
        }
    }

    /// Subagent threads of the subagent scenes: running, finished.
    nonisolated static let runningChild = "01a27995-941e-7041-8b8d-6c7d5ae3fc81"
    nonisolated static let finishedChild = "01a27995-941e-7041-8b8d-6c7d5ae3fc82"

    /// Daemon that stays orphaned; a restart does nothing.
    private struct OrphanedDaemon: CodexDaemonControl {
        static let pid: Int32 = 93124
        func runningPID() -> Int32? { Self.pid }
        func restart() async throws {}
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        do {
            let sessions = home.appending(path: "sessions/2026/12/04")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: fixtures.appending(path: "rollout-embedded.jsonl"),
                to: sessions.appending(path: "rollout-2026-12-04T10-03-50-\(embeddedThread).jsonl")
            )
            let open = try String(contentsOf: fixtures.appending(path: "rollout-embedded.jsonl"), encoding: .utf8)
                .split(separator: "\n").filter { !$0.contains(#""task_complete""#) }
                .map { $0.replacingOccurrences(of: #""source": "cli""#, with: #""source": "vscode""#) + "\n" }.joined()
            try Data(open.utf8).write(to: sessions.appending(path: "rollout-2026-12-04T10-03-50-\(disconnectedThread).jsonl"))
        } catch {
            print("codex-shots: \(error)")
            exit(1)
        }
        for scene in Scene.allCases {
            for (sizeName, size) in Shots.sizes where scene == .conversation || scene == .orphaned || sizeName == "laptop" {
                for dark in [false, true] {
                    let transport = FakeCodexTransport(handler: handler(
                        loaded: scene == .unresolved ? [] : [thread], shells: scene == .listedShell ? listedShells : [],
                        queue: scene == .queued ? queuedEntries : []
                    ))
                    if scene == .disconnected || scene == .orphaned { transport.setNoServer("no socket") }
                    let daemon = scene == .orphaned ? OrphanedDaemon() : nil
                    let client = CodexClient(transport: transport, orphanedDaemon: { daemon?.runningPID() }, log: { _ in })
                    // A Herdr transport gives the live session its TUI commands.
                    let herdr: FakeHerdrTransport? = scene.draft == nil ? nil : FakeHerdrTransport()
                    let codex = CodexIntegration(codexHome: home, client: client, daemon: daemon, herdr: herdr)
                    let store = FakeHerdrSessionStore(snapshot: snapshot(session: session(of: scene)))
                    let services = AppServices(
                        session: store, commands: FakeHerdrCommands(), agents: AgentRegistry([codex]), keymaps: FakeKeymapSource(),
                        terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
                        statuslines: InMemoryStatuslineStore(), markdown: TextKitMarkdownRenderer(), channel: .dev
                    )
                    services.start()
                    // The chat reads the commands when the draft turns into "/", once the session is live.
                    let typing = Task { @MainActor in
                        guard let draft = scene.draft else { return }
                        try? await Task.sleep(for: .milliseconds(1000))
                        services.drafts[SampleChat.pane].text = "/"
                        try? await Task.sleep(for: .milliseconds(500))
                        services.drafts[SampleChat.pane].text = draft
                    }
                    let replay = Task { await Self.replay(scene, on: transport) }
                    let url = directory.appending(path: "codex-\(scene.rawValue)-\(sizeName)-\(dark ? "dark" : "light").png")
                    let selection = scene == .subagentView
                        ? TranscriptNavigation.Selection(session: AgentSessionID(kind: .codex, value: thread), subagent: "call_tests")
                        : nil
                    Snapshot.write(
                        ChatView(
                            pane: SampleChat.pane, selection: .constant(selection),
                            expansion: RowExpansion(expandsByDefault: [.conversation, .listedShell, .subagents].contains(scene))
                        )
                        .environment(services),
                        size: size, dark: dark, to: url,
                        settle: .milliseconds(2500)
                    )
                    replay.cancel()
                    typing.cancel()
                    client.stop()
                    print(url.path)
                }
            }
        }
    }

    private static func session(of scene: Scene) -> String? {
        switch scene {
        case .unresolved, .orphaned: nil
        case .embedded: embeddedThread
        case .disconnected: disconnectedThread
        default: thread
        }
    }

    /// The fixture snapshot with the Claude pane `w1:p2` running Codex; `session` is the thread Herdr reports, `status`
    /// the agent status (fixture: `working`).
    static func snapshot(session: String?, status: String = "working") -> SessionSnapshot {
        let claude = #""agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"11111111-2222-3333-4444-555555555555"},"#
        let codex = session.map { #""agent_session":{"source":"herdr:codex","agent":"codex","kind":"id","value":"\#($0)"},"# } ?? ""
        let json = Fixtures.snapshotJSON
            .replacingOccurrences(of: claude, with: codex)
            .replacingOccurrences(of: #""agent":"claude""#, with: #""agent":"codex""#)
            .replacingOccurrences(of: "✳ Fix the parser", with: "demo")
            .replacingOccurrences(of: #""terminal_title_stripped":"Fix the parser""#, with: #""terminal_title_stripped":"demo""#)
            .replacingOccurrences(of: #""agent_status":"working""#, with: #""agent_status":"\#(status)""#)
        return try! JSONValue.parse(Data(json.utf8))["snapshot"]!.decode(SessionSnapshot.self)
    }

    private static func fixture(_ name: String) -> [JSONValue] {
        let url = fixtures.appending(path: "\(name).json")
        guard let data = try? Data(contentsOf: url), let root = try? JSONValue.parse(data) else {
            print("codex-shots: cannot read \(url.path); run from the package root")
            exit(1)
        }
        return root["messages"]?.arrayValue ?? []
    }

    /// Result of the client request `method` in fixture `name`.
    private static func result(_ method: String, in name: String) -> JSONValue {
        let messages = fixture(name)
        let request = messages.first { $0["dir"] == "out" && $0["msg"]?["method"]?.stringValue == method }
        let id = request?["msg"]?["id"]
        return messages.first { $0["dir"] == "in" && $0["msg"]?["id"] == id && $0["msg"]?["method"] == nil }?["msg"]?["result"] ?? [:]
    }

    /// A dev server started in the latest turn of the history, running at the attach: `thread/turns/list` omits its
    /// command item, the daemon lists its process (Q12, Background Terminals).
    static let listedShells: [JSONValue] = [
        ["itemId": "call_listed", "processId": "48214", "command": "npm run dev", "cwd": "/Users/demo/app"],
    ]

    /// Server queue of the `queued` scene: a prompt from the chat and one from `codex queue`.
    static let queuedEntries: [JSONValue] = [
        ["id": "q1", "clientUserMessageId": "chat-1", "responsesapiClientMetadata": .null,
         "input": [["type": "text", "text": "Then run the full suite once more.", "text_elements": []]]],
        ["id": "q2", "clientUserMessageId": .null, "responsesapiClientMetadata": .null,
         "input": [["type": "text", "text": "Update the changelog when you are done.", "text_elements": []]]],
    ]

    static func handler(loaded: [String], shells: [JSONValue] = [], queue: [JSONValue] = []) -> FakeCodexTransport.Handler {
        let resume = result("thread/resume", in: "resume-paged")
        let items = result("thread/items/list", in: "resume-paged")
        let turns = result("thread/turns/list", in: "resume-paged")
        let models = result("model/list", in: "settings-model-skills")
        let root = thread
        return { method, params in
            switch method {
            case "thread/loaded/list": return .result(["data": .array(loaded.map(JSONValue.string))])
            case "thread/read" where params["threadId"]?.stringValue == runningChild:
                return .result(["thread": ["id": .string(runningChild), "agentNickname": "Faraday", "agentRole": "tester", "status": ["type": "active"]]])
            case "thread/read" where params["threadId"]?.stringValue == finishedChild:
                return .result(["thread": ["id": .string(finishedChild), "agentNickname": "Hopper", "status": ["type": "idle"]]])
            case "thread/read": return .result(["thread": resume["thread"] ?? .null])
            case "thread/turns/list" where params["threadId"]?.stringValue != root:
                return .result(["data": [], "nextCursor": .null])
            case "thread/resume": return .result(resume)
            case "thread/items/list": return .result(params["cursor"] == nil ? items : ["data": [], "nextCursor": .null])
            case "thread/turns/list": return .result(params["cursor"] == nil ? turns : ["data": [], "nextCursor": .null])
            case "model/list": return .result(models)
            case "thread/backgroundTerminals/list": return .result(["data": .array(shells), "nextCursor": .null])
            case "thread/queue/list": return .result(["data": .array(queue), "nextCursor": .null])
            case "skills/list":
                return .result(["data": [["cwd": "/p", "skills": [[
                    "name": "imagegen", "description": "Generate or edit images", "path": "/skills/imagegen/SKILL.md",
                    "scope": "system", "enabled": true,
                ]]]]])
            default: return .result([:])
            }
        }
    }

    /// Pushes the recorded notifications of the main thread once the client resumed it, then the scene's request.
    private static func replay(_ scene: Scene, on transport: FakeCodexTransport) async {
        guard scene != .unresolved, scene != .embedded, scene != .disconnected, scene != .orphaned, scene != .listedShell else {
            return
        }
        while transport.requests("thread/resume").isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
            if Task.isCancelled { return }
        }
        try? await Task.sleep(for: .milliseconds(200))
        for name in ["turn-tui-think", "approval-command-app", "approval-file-change-tui"] {
            for message in fixture(name) where message["dir"] == "in" {
                guard let msg = message["msg"], msg["id"] == nil, msg["params"]?["threadId"]?.stringValue == thread,
                      msg["method"]?.stringValue != "serverRequest/resolved"
                else { continue }
                transport.push(msg)
            }
        }
        transport.notify("turn/plan/updated", [
            "threadId": .string(thread), "turnId": "plan-turn", "explanation": "Fix the flaky retry test.",
            "plan": [
                ["step": "Reproduce the failure", "status": "completed"],
                ["step": "Pin the clock in the retry loop", "status": "inProgress"],
                ["step": "Run the suite twice", "status": "pending"],
            ],
        ])
        if let settings = fixture("request-user-input").first(where: { $0["msg"]?["method"] == "thread/settings/updated" })?["msg"] {
            transport.push(settings)
        }
        let request: (name: String, method: String)? = switch scene {
        case .approval: ("approval-command-app", "item/commandExecution/requestApproval")
        case .question: ("request-user-input", "item/tool/requestUserInput")
        default: nil
        }
        if let request, let msg = fixture(request.name).first(where: { $0["msg"]?["method"]?.stringValue == request.method })?["msg"] {
            transport.push(msg)
        }
        if scene == .asyncQuestion || scene == .asyncReply { askAsync(answered: scene == .asyncReply, on: transport) }
        if scene == .backgroundShell || scene == .polling { startBackgroundShell(on: transport, polling: scene == .polling) }
        if scene == .queued { runTurnWithQueue(on: transport) }
        if scene == .subagents || scene == .subagentView { spawnSubagents(on: transport) }
    }

    /// A dev server that outlives its turn as a unified-exec process, as Codex 0.177.4 reports it (`docs/research/codex.md`
    /// Q12, Background Terminals).
    private static func startBackgroundShell(on transport: FakeCodexTransport, polling: Bool) {
        let thread = JSONValue.string(thread)
        let started = (Date.now.timeIntervalSince1970 - 154) * 1000
        transport.notify("turn/started", ["threadId": thread, "turn": ["id": "shell-turn", "status": "inProgress"]])
        transport.notify("item/started", [
            "threadId": thread, "turnId": "shell-turn",
            "item": [
                "type": "commandExecution", "id": "call_dev", "command": "/bin/zsh -lc 'npm run dev'", "cwd": "/Users/demo/app",
                "processId": "48213", "source": "unifiedExecStartup", "status": "inProgress",
                "commandActions": [["type": "unknown", "command": "npm run dev"]], "startedAtMs": .double(started),
            ],
        ])
        if polling {
            transport.notify("item/commandExecution/terminalInteraction", [
                "threadId": thread, "turnId": "shell-turn", "itemId": "call_dev", "processId": "48213", "stdin": "",
            ])
            return
        }
        transport.notify("item/commandExecution/outputDelta", [
            "threadId": thread, "turnId": "shell-turn", "itemId": "call_dev",
            "delta": "> app@1.0.0 dev\n> vite\n\n  VITE v6.0.3  ready in 412 ms\n  ➜  Local:   http://localhost:5173/\n",
        ])
        transport.notify("item/completed", [
            "threadId": thread, "turnId": "shell-turn",
            "item": ["type": "agentMessage", "id": "msg_dev", "text": "The dev server runs on http://localhost:5173/."],
        ])
        transport.notify("turn/completed", ["threadId": thread, "turn": ["id": "shell-turn", "status": "completed", "durationMs": 3100]])
    }

    /// A running turn while the server queue holds two prompts (`queuedEntries`, listed after `thread/queue/changed`).
    private static func runTurnWithQueue(on transport: FakeCodexTransport) {
        let thread = JSONValue.string(thread)
        transport.notify("turn/started", ["threadId": thread, "turn": ["id": "queue-turn", "status": "inProgress"]])
        transport.notify("item/completed", [
            "threadId": thread, "turnId": "queue-turn",
            "item": ["type": "userMessage", "id": "queue-prompt", "content": [["type": "text", "text": "Pin the clock in the retry loop."]]],
        ])
        transport.notify("item/started", [
            "threadId": thread, "turnId": "queue-turn",
            "item": ["type": "agentMessage", "id": "queue-reply", "text": ""],
        ])
        transport.notify("item/agentMessage/delta", [
            "threadId": thread, "turnId": "queue-turn", "itemId": "queue-reply", "delta": "Pinning the clock in `RetryLoop` now",
        ])
        transport.notify("thread/queue/changed", ["threadId": thread])
    }

    /// A review, then two subagents as multi-agent v2 reports them (`docs/research/codex.md` Q12): both start in one
    /// root turn; the docs agent finishes, the tests agent still streams its reply and runs a command.
    private static func spawnSubagents(on transport: FakeCodexTransport) {
        func item(_ turn: String, _ item: JSONValue, thread: String = thread, started: Bool = false) {
            transport.notify(started ? "item/started" : "item/completed", ["threadId": .string(thread), "turnId": .string(turn), "item": item])
        }
        func turn(_ id: String, thread: String = thread, root: String, completed: Bool) {
            transport.notify(completed ? "turn/completed" : "turn/started", [
                "threadId": .string(thread),
                "turn": ["id": .string(id), "rootTurnId": .string(root), "status": completed ? "completed" : "inProgress", "durationMs": 4200],
            ])
        }
        func activity(_ id: String, _ kind: String, _ child: String, _ path: String, at ms: Double) -> JSONValue {
            ["type": "subAgentActivity", "id": .string(id), "kind": .string(kind), "agentThreadId": .string(child),
             "agentPath": .string(path), "model": "gpt-5.5", "reasoningEffort": "medium", "startedAtMs": .double(ms)]
        }
        let now = Date().timeIntervalSince1970 * 1000
        turn("review-turn", root: "review-turn", completed: false)
        item("review-turn", ["type": "enteredReviewMode", "id": "review-in", "review": "current changes"])
        item("review-turn", ["type": "agentMessage", "id": "review-text", "text": "No findings in the retry change."])
        item("review-turn", ["type": "exitedReviewMode", "id": "review-out", "review": "No findings"])
        turn("review-turn", root: "review-turn", completed: true)

        turn("spawn-turn", root: "spawn-turn", completed: false)
        item("spawn-turn", ["type": "userMessage", "id": "spawn-prompt", "content": [["type": "text", "text": "Check the retry fix: run the tests and review the docs, in parallel."]]])
        item("spawn-turn", activity("call_tests", "started", runningChild, "/root/tests", at: now - 95_000))
        item("spawn-turn", activity("call_docs", "started", finishedChild, "/root/docs", at: now - 94_000))
        item("spawn-turn", ["type": "agentMessage", "id": "spawn-reply", "text": "Two agents are on it: one runs the tests, one checks the docs."])
        turn("spawn-turn", root: "spawn-turn", completed: true)

        turn("docs-turn", thread: finishedChild, root: "spawn-turn", completed: false)
        item("docs-turn", ["type": "agentMessage", "id": "docs-reply", "text": "The docs match the change."], thread: finishedChild)
        item("spawn-turn", activity("subagent-completed-docs-turn", "completed", finishedChild, "/root/docs", at: now - 52_000))
        turn("docs-turn", thread: finishedChild, root: "spawn-turn", completed: true)

        transport.notify("thread/status/changed", ["threadId": .string(runningChild), "status": ["type": "active", "activeFlags": []]])
        turn("tests-turn", thread: runningChild, root: "spawn-turn", completed: false)
        item("tests-turn", ["type": "agentMessage", "id": "tests-note", "text": "Running the retry tests twice to rule out flakiness."], thread: runningChild)
        item("tests-turn", [
            "type": "commandExecution", "id": "tests-cmd", "command": "swift test --filter RetryTests", "cwd": "/tmp/work",
            "status": "inProgress", "commandActions": [],
        ], thread: runningChild, started: true)
    }

    /// An async question message as Codex 0.177.4 sends it (`docs/research/codex.md` Q12), answered by a reply envelope.
    private static func askAsync(answered: Bool, on transport: FakeCodexTransport) {
        transport.notify("item/completed", [
            "threadId": .string(thread), "turnId": "ask-turn",
            "item": [
                "type": "agentMessage", "id": "call_ask", "text": "Which env?\n- Staging\n- Prod\n\nAnything to skip?",
                "phase": "final_answer", "delivery": "async",
                "questions": [["title": "Which env?", "options": ["Staging", "Prod"]], ["title": "Anything to skip?", "options": nil]],
            ],
        ])
        guard answered else { return }
        let envelope = AsyncQuestions.envelope([
            QuestionReply(questionID: AsyncQuestions.questionID(item: "call_ask", index: 0), question: "Which env?", answer: "Staging"),
            QuestionReply(
                questionID: AsyncQuestions.questionID(item: "call_ask", index: 1), question: "Anything to skip?",
                answer: "Skip the migration tests for now."
            ),
        ])
        transport.notify("item/completed", [
            "threadId": .string(thread), "turnId": "ask-turn",
            "item": ["type": "userMessage", "id": "reply_ask", "content": [["type": "text", "text": .string(envelope)]]],
        ])
    }
}
