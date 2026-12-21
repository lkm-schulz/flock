import AgentKit
import AppKit
@testable import CodexKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import KeymapKit
import ShellKit
import Synchronization
import SwiftUI
import TestSupport
import ThemeKit

/// Esc Esc in the prompt of an idle Codex chat with an empty draft opens the rewind picker of the Codex TUI in the
/// terminal view, and the split returns to chat with the rewound prompt as draft once the picker closed; one Escape
/// leaves the chat. Offscreen window (`WindowShell`) over the in-memory app-server of `CodexShots` and a Herdr double
/// whose pane screens follow the keys the app sends (Codex 0.177.4 screens, docs/research/codex.md Q11); run from the
/// package root. Fails (exit status 1) on any other outcome.
@MainActor
enum CodexRewindProbe {
    private static let offscreen = OffscreenWindows()

    /// The pane screen the Herdr double serves; keys move it on as the Codex TUI does.
    private final class Pane: Sendable {
        let screen = Mutex(CodexRewindProbe.screen(composer: nil))
        let sent = Mutex<[[String]]>([])
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let home = FileManager.default.temporaryDirectory.appending(path: "codex-rewind-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = FakeCodexTransport(handler: CodexShots.handler(loaded: [CodexShots.thread]))
        let client = CodexClient(transport: transport, orphanedDaemon: { nil }, log: { _ in })
        let pane = Pane()
        let herdr = FakeHerdrTransport()
        herdr.setHandler { request in
            switch request.method {
            case "pane.read":
                return ["read": ["text": .string(pane.screen.withLock { $0 })]]
            case "pane.send_keys":
                let keys = request.params["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
                pane.sent.withLock { $0.append(keys) }
                pane.screen.withLock { screen in
                    switch keys {
                    case ["esc", "esc"]: screen = Self.screen(composer: nil, footer: Self.browsingFooter)
                    case ["ctrl+c"]: screen = Self.screen(composer: nil)
                    default: break
                    }
                }
                return .null
            default:
                return FakeHerdrTransport.defaultReply(request)
            }
        }
        let codex = CodexIntegration(codexHome: home, client: client, daemon: nil, herdr: herdr)
        let services = AppServices(
            session: FakeHerdrSessionStore(snapshot: CodexShots.snapshot(session: CodexShots.thread, status: "idle")),
            commands: FakeHerdrCommands(), agents: AgentRegistry([codex]), keymaps: FakeKeymapSource(),
            terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: .system),
            statuslines: InMemoryStatuslineStore(), markdown: TextKitMarkdownRenderer(), channel: .dev
        )
        services.start()
        let model = WindowModel(services: services)
        model.layout = SplitLayout(pane: SampleChat.pane)
        model.isRestored = true
        let window = UnconstrainedWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 800), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WindowShell(model: model).environment(services))
        offscreen.adopt(window)
        window.orderFrontRegardless()
        // As `RootView` does: key presses reach the window model.
        model.attach(to: window)
        pump(3)
        var failures: [String] = []
        let mode = { model.layout.focusedSplit.mode }
        guard let prompt = services.chatFeeds.feed(for: AgentSessionID(kind: .codex, value: CodexShots.thread))?.conversation.items.last(where: {
            if case .userPrompt = $0.content { true } else { false }
        }), case let .userPrompt(promptText) = prompt.content else {
            print("codex rewind probe: FAIL no prompt in the chat")
            exit(1)
        }

        model.pressKeyInFocusedSplit(KeyChord(.esc))
        pump(0.3)
        if mode() != .chat { failures.append("one Escape left the chat (\(mode()))") }
        model.pressKeyInFocusedSplit(KeyChord(.esc))
        pump(1.0)
        if mode() != .terminal { failures.append("Esc Esc did not show the terminal (\(mode()))") }
        if pane.sent.withLock({ $0 }) != [["esc", "esc"]] { failures.append("keys sent: \(pane.sent.withLock { $0 })") }
        Snapshot.capture(window, to: directory.appending(path: "codex-rewind-picker.png")).waitUntilExit()

        // Enter in the picker: the TUI reverts, prefills the composer and the daemon reports the revert.
        pane.screen.withLock { $0 = Self.screen(composer: promptText.text) }
        transport.notify("thread/reverted", ["threadId": .string(CodexShots.thread)])
        pump(2.0)
        if mode() != .chat { failures.append("the split stayed in \(mode()) after the picker closed") }
        let draft = services.drafts[SampleChat.pane].text
        if draft != promptText.text { failures.append("draft \(draft.debugDescription), expected \(promptText.text.debugDescription)") }
        if pane.sent.withLock({ $0.last }) != ["ctrl+c"] { failures.append("composer not cleared: \(pane.sent.withLock { $0 })") }
        Snapshot.capture(window, to: directory.appending(path: "codex-rewind-draft.png")).waitUntilExit()

        client.stop()
        window.orderOut(nil)
        print(directory.path)
        if failures.isEmpty {
            print("codex rewind probe: pass")
        } else {
            for failure in failures { print("codex rewind probe: FAIL \(failure)") }
            exit(1)
        }
    }

    nonisolated static let browsingFooter = "  Browsing transcript · ↑↓/jk scroll · ←→/hl prompts · ⌃t details · ↵ rewind · esc back"

    /// A Codex 0.177.4 bottom screen: `composer` text, or the dim placeholder for nil.
    nonisolated static func screen(composer: String?, footer: String = "  ← for agents · ? for shortcuts") -> String {
        let rule = "\u{1B}[0m\u{1B}[38;2;128;128;128m" + String(repeating: "─", count: 100) + "\u{1B}[0m"
        let rows = composer.map { text in
            text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .map { $0.offset == 0 ? "\u{1B}[1m›\u{1B}[0m \($0.element)" : "  \($0.element)" }
        } ?? ["\u{1B}[1m›\u{1B}[0m \u{1B}[2mAsk Codex to do anything\u{1B}[0m"]
        return ([rule] + rows + [rule, "  mock-model default · /tmp/work", footer]).joined(separator: "\r\n")
    }
}
