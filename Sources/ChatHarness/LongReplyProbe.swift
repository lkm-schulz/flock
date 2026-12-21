import AgentKit
import AppKit
@testable import CodexKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import SwiftUI
import TestSupport
import ThemeKit

/// Opens a `ChatView` whose conversation holds a reply taller than the transcript (a 30-section reply is cut above
/// "About N More Lines"), hosted as `ChatViewCache` hosts a chat, and counts the Markdown text views that cover the
/// visible part of the transcript after the conversation settles. Run from the package root (Codex fixtures).
/// Scenes:
/// - `whole`: conversation ending with the long reply, known before the show.
/// - `paged`: empty incomplete snapshot first, the conversation 300 ms later.
/// - `codex`: `CodexIntegration` over a fake app-server whose history pages hold the long reply (first page) and an
///   older turn (second page), as after an app relaunch.
/// - `notice`: `whole`, then a notice item appended after the first show settled.
/// - `after`: `whole`, then a short turn appended.
/// - `afterOpen`: the long reply followed by a short turn, known before the show.
/// - `stream`: check the preceding answer and the live text separately as a new reply grows.
/// Fails (exit status 1) when a scene shows no text view in the visible part: the transcript draws blank until the
/// user scrolls. `sections` sets the length of the reply (default 30).
@MainActor
enum LongReplyProbe {
    private enum Scene: String, CaseIterable { case whole, paged, codex, notice, after, afterOpen, stream }

    static func run(directory: URL, sections: Int) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        UserDefaults.standard.set(true, forKey: PreferenceKey.chatBubbles)
        defer { UserDefaults.standard.removeObject(forKey: PreferenceKey.chatBubbles) }
        var passed = true
        for scene in Scene.allCases {
            passed = run(scene, sections: sections, directory: directory) && passed
        }
        print(passed ? "PASS: every transcript drew rows" : "FAIL: see the lines marked <--")
        return passed
    }

    private static func run(_ scene: Scene, sections: Int, directory: URL) -> Bool {
        autoreleasepool {
            var edge: ScrollEdge?
            let observer = TranscriptScrollObserver { _, _, new in edge = new }
            let items = items(sections: sections)
            let session = FakeAgentSession(id: SampleChat.agentSession, pane: SampleChat.pane)
            switch scene {
            case .whole, .notice, .after: session.send(.reset(items, isComplete: true))
            case .afterOpen, .stream: session.send(.reset(items + shortTurn, isComplete: true))
            case .paged: session.send(.reset([], isComplete: false))
            case .codex: break
            }
            let home = FileManager.default.temporaryDirectory.appending(path: "long-reply-probe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: home) }
            let client = CodexClient(transport: FakeCodexTransport(handler: codexHandler(sections: sections)), log: { _ in })
            defer { client.stop() }
            let agent: any AgentIntegration = scene == .codex
                ? CodexIntegration(codexHome: home, client: client, herdr: nil)
                : FakeAgentIntegration(kind: .claude, displayName: "Claude Code", sessions: [session])
            let snapshot = scene == .codex ? CodexShots.snapshot(session: CodexShots.thread, status: "idle") : SampleChat.idleSnapshot
            let services = AppServices(
                session: FakeHerdrSessionStore(snapshot: snapshot), commands: FakeHerdrCommands(),
                agents: AgentRegistry([agent]), keymaps: FakeKeymapSource(), terminals: FakeTerminalFeedFactory(),
                themes: InMemoryThemeStore(theme: .system), statuslines: InMemoryStatuslineStore(),
                markdown: TextKitMarkdownRenderer(), channel: .dev
            )
            services.start()
            let view = ChatView(pane: SampleChat.pane).environment(services).environment(\.transcriptScrollObserver, observer)
            let (window, host) = open(view, size: CGSize(width: 1100, height: 800))
            defer { window.orderOut(nil); window.close() }
            switch scene {
            case .paged:
                Snapshot.pump(host, for: .milliseconds(300))
                session.send(.reset(items, isComplete: true))
            case .notice:
                Snapshot.pump(host, for: .milliseconds(1500))
                let notice = Notice(kind: .warning, text: "HerdrView could not load the rate limits.")
                session.send(.upsert([ConversationItem(id: "problem:limits", timestamp: Date(), content: .notice(notice))]))
            case .after:
                Snapshot.pump(host, for: .milliseconds(1500))
                session.send(.reset(items + shortTurn, isComplete: true))
            case .stream:
                Snapshot.pump(host, for: .milliseconds(1500))
                session.send(.upsert([ConversationItem(id: "question", content: .userPrompt(UserPrompt(text: "Continue")))]))
                for length in [32, 128, 256, 512] {
                    let text = "Streaming " + String(reply(sections: 1).prefix(length))
                    session.send(.upsert([ConversationItem(
                        id: "live", content: .assistantText(text), isProvisional: true, isFinalAnswer: true
                    )]))
                    Snapshot.pump(host, for: .milliseconds(150))
                    let visible = visibleTextViews(in: host)
                    guard visible.contains(where: { $0.string.contains("You are welcome") }),
                          visible.contains(where: { $0.string.contains("Streaming") }) else {
                        print("stream: missing history or live reply at \(length) characters <--")
                        return false
                    }
                }
            case .whole, .codex, .afterOpen:
                break
            }
            Snapshot.pump(host, for: .milliseconds(2500))
            let url = directory.appending(path: "long-reply-\(scene.rawValue).png")
            Snapshot.capture(window, to: url).waitUntilExit()
            print(url.path)
            let shown = visibleTextViews(in: host).count
            let passed = shown > 0
            print(String(
                format: "%@: content %.0f, offset %.0f, distance to end %.1f, text views in view %d%@",
                scene.rawValue, edge?.contentHeight ?? -1, edge?.offset ?? -1, edge?.distanceToBottom ?? -1, shown,
                passed ? "" : " <--"
            ))
            return passed
        }
    }

    /// A window whose content is a container with an autoresizing hosting view without sizing options, as
    /// `ChatViewCache` hosts a chat; the probe reproduced fewer blank transcripts with `Snapshot.open`.
    private static func open<V: View>(_ view: V, size: CGSize) -> (NSWindow, NSView) {
        let (window, _) = Snapshot.open(Color.clear, size: size, dark: false)
        let container = NSView(frame: CGRect(origin: .zero, size: size))
        container.autoresizesSubviews = true
        let host = NSHostingView(rootView: AnyView(view))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = container.bounds
        container.addSubview(host)
        window.contentView = container
        return (window, container)
    }

    /// Markdown text views of the transcript that intersect its visible rect.
    private static func visibleTextViews(in host: NSView) -> [MarkdownNSTextView] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let scrolls = all(host).compactMap { $0 as? NSScrollView }
        guard let scroll = scrolls.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
              let document = scroll.documentView
        else { return [] }
        let visible = scroll.contentView.bounds
        return all(document).compactMap { $0 as? MarkdownNSTextView }.filter { $0.convert($0.bounds, to: document).intersects(visible) }
    }

    /// Reply of `sections` sections with a heading, a paragraph, a list, a code block and a table each; 30 sections are
    /// about 420 source lines.
    static func reply(sections: Int) -> String {
        let vocabulary = "the parser keeps every token of the stream and folds whitespace before it hands the result to the renderer"
            .split(separator: " ")
        return (1 ... max(1, sections)).map { section in
            let paragraph = (0 ..< 80).map { vocabulary[(section + $0) % vocabulary.count] }.joined(separator: " ")
            return """
            ## Section \(section)

            \(paragraph) **bold** and `code` here.

            - first item of the list
            - second item with `inline code`
            - third item

            ```swift
            let value = parse(input)
            print(value)
            ```

            | a | b |
            | --- | --- |
            | 1 | 2 |
            """
        }.joined(separator: "\n\n")
    }

    /// `CodexShots.handler` with a history of two pages: the turn with the long reply, then an older turn.
    private static func codexHandler(sections: Int) -> FakeCodexTransport.Handler {
        let base = CodexShots.handler(loaded: [CodexShots.thread])
        let now = Date().timeIntervalSince1970
        func turn(_ id: String, prompt: String, reply: String, at time: Double) -> JSONValue {
            [
                "id": .string(id), "rootTurnId": .string(id), "itemsView": "full", "status": "completed",
                "startedAt": .double(time), "completedAt": .double(time + 9), "durationMs": 9000,
                "items": [
                    ["type": "userMessage", "id": .string("\(id)-prompt"), "content": [["type": "text", "text": .string(prompt)]]],
                    ["type": "agentMessage", "id": .string("\(id)-reply"), "text": .string(reply), "phase": "final_answer"],
                ],
            ]
        }
        let latest = turn("turn-2", prompt: "Write a long reply.", reply: reply(sections: sections), at: now - 60)
        let older = turn("turn-1", prompt: "Hello", reply: "Hi.", at: now - 90)
        let thread = CodexShots.thread
        return { method, params in
            guard method == "thread/turns/list", params["threadId"]?.stringValue == thread else { return base(method, params) }
            if params["cursor"] == nil { return .result(["data": [latest], "nextCursor": "older"]) }
            return .result(["data": [older], "nextCursor": .null])
        }
    }

    private static var shortTurn: [ConversationItem] {
        [
            ConversationItem(id: "u3", timestamp: Date(), content: .userPrompt(UserPrompt(text: "Thanks"))),
            ConversationItem(id: "a3", timestamp: Date(), content: .assistantText("You are welcome.")),
            ConversationItem(id: "e3", timestamp: Date(), content: .turnEnded(TurnEnd(durationMilliseconds: 1000))),
        ]
    }

    private static func items(sections: Int) -> [ConversationItem] {
        let now = Date()
        return [
            ConversationItem(id: "u1", timestamp: now.addingTimeInterval(-90), content: .userPrompt(UserPrompt(text: "Hello"))),
            ConversationItem(id: "a1", timestamp: now.addingTimeInterval(-80), content: .assistantText("Hi.")),
            ConversationItem(id: "u2", timestamp: now.addingTimeInterval(-60), content: .userPrompt(UserPrompt(text: "Write a long reply."))),
            ConversationItem(id: "a2", timestamp: now, content: .assistantText(reply(sections: sections))),
            ConversationItem(id: "e2", timestamp: now, content: .turnEnded(TurnEnd(durationMilliseconds: 9000))),
        ]
    }
}
