import AgentKit
import AppKit
import ClaudeKit
import CodexKit
import Foundation
@testable import HerdrViewUI
import KeymapKit
import SwiftUI
import TestSupport

/// Settings › Chat Keys with harness sections for Claude Code and Codex over temporary config files, light and dark:
/// - `idle`: a chat keymap file that rebinds line scrolling, has one unknown key and one key sequence.
/// - `recording`: the recorder adding a binding to Scroll Down One Line; `refused`: the same after ⌃A; `recorded`: the
///   same after a key event for ⌥L reached the window, with the saved file printed.
/// - `conflicts`: bindings taken by the Herdr prefix and shared with another chat action.
enum ChatKeysShots {
    private static let files: [(name: String, json: String)] = [
        ("idle", #"{"bindings": {"scroll:lineUp": ["alt+k"], "scroll:lineDown": ["alt+j", "ctrl+bogus"], "scroll:halfPageDown": ["ctrl+x ctrl+d"]}}"#),
        ("conflicts", #"{"bindings": {"scroll:lineUp": ["alt+k", "ctrl+b"], "scroll:halfPageUp": ["ctrl+home"]}}"#),
    ]

    @MainActor static func run(directory: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "chat-keys-shots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let refusal = ChatKeyRecording.refusal(KeyChord(.character("a"), modifiers: .ctrl))?.message
        let altL = KeyChord(.character("l"), modifiers: .alt)
        let shots: [(name: String, file: String, view: ChatKeysSettings, press: KeyChord?)] = [
            ("idle", "idle", ChatKeysSettings(), nil),
            ("recording", "idle", ChatKeysSettings(recording: .init(action: .lineDown)), nil),
            ("refused", "idle", ChatKeysSettings(recording: .init(action: .lineDown), refusal: refusal), nil),
            ("recorded", "idle", ChatKeysSettings(recording: .init(action: .lineDown)), altL),
            ("conflicts", "conflicts", ChatKeysSettings(), nil),
        ]
        for shot in shots {
            for dark in [false, true] {
                let home = root.appending(path: "\(shot.name)-\(dark)")
                let keysURL = home.appending(path: "chat-keys.json")
                do {
                    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                    try Data(files.first { $0.name == shot.file }!.json.utf8).write(to: keysURL)
                } catch {
                    print("chat-keys-shots: \(error)")
                    exit(1)
                }
                let services = services(home: home, keysURL: keysURL, dark: dark)
                services.start()
                let url = directory.appending(path: "settings-chat-keys-\(shot.name)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    shot.view.environment(services), size: CGSize(width: 640, height: 1240), dark: dark, to: url,
                    settle: .milliseconds(800), prepare: shot.press.map { chord in { host in press(chord, in: host.window) } }
                )
                print(url.path)
                if shot.press != nil, let saved = try? String(contentsOf: keysURL, encoding: .utf8) {
                    print("chat-keys.json after the key press:\n\(saved)")
                }
            }
        }
    }

    /// Sends a key down event for `chord` through the window, as a key press reaches the recorder.
    @MainActor private static func press(_ chord: KeyChord, in window: NSWindow?) {
        guard let window, let fields = chord.keyEvent, let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: fields.modifierFlags),
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: fields.characters, charactersIgnoringModifiers: fields.characters, isARepeat: false,
            keyCode: fields.keyCode
        ) else {
            print("chat-keys-shots: no key event for \(chord)")
            exit(1)
        }
        window.sendEvent(event)
    }

    @MainActor private static func services(home: URL, keysURL: URL, dark: Bool) -> AppServices {
        let store = FakeHerdrSessionStore(snapshot: Fixtures.snapshot)
        let claude = FakeAgentIntegration(
            kind: .claude, displayName: "Claude Code",
            chatKeySettings: ClaudeChatKeySettings(url: home.appending(path: "keybindings.json"))
        )
        let codex = FakeAgentIntegration(
            kind: .codex, displayName: "Codex", chatKeySettings: CodexChatKeySettings(codexHome: home.appending(path: "codex"))
        )
        return AppServices(
            session: store, commands: FakeHerdrCommands(), agents: AgentRegistry([claude, codex]), keymaps: FakeKeymapSource(),
            terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: dark ? .vesper : .system),
            statuslines: InMemoryStatuslineStore(), chatKeymaps: FileChatKeymapStore(url: keysURL),
            markdown: TextKitMarkdownRenderer(), channel: .release
        )
    }
}
