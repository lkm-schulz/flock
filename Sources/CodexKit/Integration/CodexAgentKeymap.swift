import AgentKit
import Foundation
import KeymapKit

/// Maps Codex TUI key actions to agent key actions. Pure.
///
/// Mirrored: `global.open_external_editor` (the chat external editor), `editor.move_up` and `editor.move_down`
/// (prompt history recall; the key reaches the prompt when the draft is not an empty or recalled prompt, as Codex moves
/// the cursor then), and `chat.interrupt_turn` (`AgentKeyAction.interruptTurn`: stops a running turn only, unlike
/// `interrupt`, which would also quit the agent on a second idle press). Its default Esc stays shadowed by the fixed
/// Esc, which interrupts a running turn as well. Every other action maps to nil, so the key press reaches the focused
/// view: the prompt text view covers submit, newline and editing. `queue` (Tab) and queued message edit stay unmapped:
/// the chat queues with Return while a turn runs, sends the queue and the draft into the turn with the send-now chat key
/// (`ChatKeyAction.sendNow`, `turn/steer`), and takes queued prompts back with Up in an empty prompt, as in every chat,
/// where Tab completes. The chat has no equivalent of the rest (transcript overlay, copy, voice, reasoning effort
/// steps, permission mode steps).
public enum CodexKeyRouter {
    public static func action(context: String, action: String) -> AgentKeyAction? {
        switch (context, action) {
        case ("global", "open_external_editor"): .externalEditor
        case ("chat", "interrupt_turn"): .interruptTurn
        case ("editor", "move_up"): .history(offset: -1)
        case ("editor", "move_down"): .history(offset: 1)
        default: nil
        }
    }

    /// Routing order of the contexts, most specific first; the fixed bindings precede them.
    public static let chatContexts = ["chat", "composer", "editor", "global"]
}

extension AgentKeymap {
    /// The agent-neutral form of a Codex keymap: the fixed bindings the chat mirrors, then the bindings of the listed
    /// contexts of `keymap` (all active).
    ///
    /// Fixed: Esc (`fixed.backtrack`: interrupts a running turn, withdraws, or opens the rewind picker on a double
    /// press) and Shift+Tab
    /// (`fixed.cycle_collaboration_mode`: toggles Default and Plan). Codex reserves both (`CodexKeymap.reserved`), so
    /// `config.toml` cannot rebind them; they route before every configurable binding.
    public init(codex keymap: CodexKeymap, configPath: String = "~/.codex/config.toml") {
        let fixed = [
            AgentKeyBinding(
                context: "fixed", sequence: [KeyChord(.esc)], name: CodexKeyAction.backtrack, action: .cancel, isActive: true
            ),
            AgentKeyBinding(
                context: "fixed", sequence: [KeyChord(.tab, modifiers: .shift)], name: CodexKeyAction.cycleCollaborationMode,
                action: .cycleMode, isActive: true
            ),
        ]
        func binding(_ codex: CodexKeyBinding) -> AgentKeyBinding {
            AgentKeyBinding(
                context: codex.context, sequence: codex.sequence, name: codex.name,
                action: CodexKeyRouter.action(context: codex.context, action: codex.action),
                isActive: CodexKeyRouter.chatContexts.contains(codex.context)
            )
        }
        let routing = CodexKeyRouter.chatContexts.flatMap { context in keymap.bindings.filter { $0.context == context } }
        self.init(
            bindings: fixed + keymap.bindings.map(binding),
            routing: fixed + routing.map(binding),
            chordTimeout: CodexKeymap.chordTimeout,
            menuItems: [
                MenuItem(title: "Toggle Plan Mode", name: CodexKeyAction.cycleCollaborationMode, action: .cycleMode, section: .modes),
                MenuItem(
                    title: "Edit Prompt in External Editor", name: CodexKeyAction.openExternalEditor, action: .externalEditor,
                    section: .actions
                ),
            ],
            configPath: configPath,
            issues: keymap.issues
        )
    }
}

/// Names of Codex key actions the chat refers to, as Codex names them in keymap conflicts.
public enum CodexKeyAction {
    public static let backtrack = "fixed.backtrack"
    public static let cycleCollaborationMode = "fixed.cycle_collaboration_mode"
    public static let openExternalEditor = "global.open_external_editor"
}

/// `AgentKeymapSource` over a `CodexKeymapSource`: each Codex keymap in its agent-neutral form.
public struct CodexAgentKeymapSource: AgentKeymapSource {
    public let codex: any CodexKeymapSource
    /// `config.toml` path as the user edits it, for Settings and messages.
    public let configPath: String

    public init(_ codex: any CodexKeymapSource, configPath: String) {
        self.codex = codex
        self.configPath = configPath
    }

    public var defaults: AgentKeymap { AgentKeymap(codex: .defaults, configPath: configPath) }

    public func keymaps() -> AsyncThrowingStream<AgentKeymap, Error> {
        let keymaps = codex.keymaps()
        let configPath = configPath
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await keymap in keymaps { continuation.yield(AgentKeymap(codex: keymap, configPath: configPath)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
