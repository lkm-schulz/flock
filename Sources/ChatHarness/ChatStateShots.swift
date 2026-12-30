import AgentKit
@testable import HerdrViewUI
import HerdrKit
import SwiftUI
import TestSupport
import ThemeKit

/// Screenshots of the conversation stream states of `ChatView`, light and dark: loading before the first snapshot,
/// older history still loading, a failure before any item, and a failure after items were shown.
@MainActor
enum ChatStateShots {
    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let failure = NSError(domain: "ChatStateShots", code: 1, userInfo: [NSLocalizedDescriptionKey: "The conversation file could not be read."])
        let scenes: [(name: String, prepare: (FakeAgentSession) -> Void, change: ((FakeAgentSession) -> Void)?)] = [
            ("loading", { $0.holdConversation() }, nil),
            ("loading-earlier", { $0.send(.reset(items, isComplete: false)) }, nil),
            ("failed", { _ in }, { $0.failConversation(failure) }),
            ("failed-with-items", { $0.send(.reset(items, isComplete: true)) }, { $0.failConversation(failure) }),
        ]
        for scene in scenes {
            for dark in [false, true] {
                let session = FakeAgentSession(id: SampleChat.agentSession, pane: SampleChat.pane)
                scene.prepare(session)
                let services = services(session: session)
                services.start()
                if let change = scene.change {
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        change(session)
                    }
                }
                let url = directory.appending(path: "chat-state-\(scene.name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    ChatView(pane: SampleChat.pane).environment(services),
                    size: CGSize(width: 1100, height: 700), dark: dark, to: url, settle: .milliseconds(900)
                )
                print(url.path)
            }
        }
    }

    private static func services(session: FakeAgentSession) -> AppServices {
        let agent = FakeAgentIntegration(kind: .claude, displayName: "Claude Code", sessions: [session])
        return AppServices(
            session: FakeHerdrSessionStore(snapshot: Fixtures.snapshot), commands: FakeHerdrCommands(),
            agents: AgentRegistry([agent]), keymaps: FakeKeymapSource(), terminals: FakeTerminalFeedFactory(),
            themes: InMemoryThemeStore(theme: .system), statuslines: InMemoryStatuslineStore(),
            markdown: TextKitMarkdownRenderer(), channel: .dev
        )
    }

    private static let items: [ConversationItem] = [
        ConversationItem(id: "u1", timestamp: Date(), content: .userPrompt(UserPrompt(text: "Summarize the build log."))),
        ConversationItem(id: "a1", timestamp: Date(), content: .assistantText("The build failed in `ChatView.swift`.")),
    ]
}
