import AgentKit
import Foundation
import KeymapKit

/// Maps Claude Code key actions to agent key actions. Pure.
///
/// Classification (docs/research/claude-keybindings.md): actions with an app equivalent run natively; actions only the
/// TUI implements send their keys to the pane; actions the prompt text view already covers (submit, newline, undo,
/// paste, clear input) or that have no visible TUI result in the app (todos, transcript, history search, stash) map to
/// nil, so the key press reaches the text view unchanged. Scrolling, interrupt and exit are chat actions of the app
/// (`ChatKeymap`, every agent) and map to nil too; `ClaudeChatKeySettings` imports their Claude Code bindings. Send now
/// is a chat action of the app as well (default Ctrl+Enter), whose agent bindings still route to `.sendNow`, which sends
/// the draft and then the pressed keys to the pane.
public enum ClaudeKeyRouter {
    public static func action(_ action: ClaudeKeyAction) -> AgentKeyAction? {
        if let command = action.commandName {
            switch command {
            case "model": return .openMenu(.model)
            case "effort": return .openMenu(.effort)
            case "fast": return .toggleFastMode
            default: return command.isEmpty ? nil : .slashCommand(command)
            }
        }
        switch action {
        case .modelPicker: return .openMenu(.model)
        case .fastMode: return .toggleFastMode
        case .externalEditor: return .externalEditor
        case .historyPrevious: return .history(offset: -1)
        case .historyNext: return .history(offset: 1)
        case .cancel: return .cancel
        case .cycleMode: return .cycleMode
        case .sendNow: return .sendNow
        case .taskBackground, .thinkingToggle, .killAgents, .queueSubmit: return .sendKeys
        default: return nil
        }
    }

    /// Contexts active in a chat split, most specific first. `Task` stays active while idle: its default chord
    /// (Ctrl+B) is the Herdr prefix, which wins anyway, and sending an idle Ctrl+B is harmless. `Scroll` belongs to the
    /// chat keymap.
    public static let chatContexts: [ClaudeKeyContext] = [.chat, .task, .global]
}

extension AgentKeymap {
    /// The agent-neutral form of a Claude Code keymap.
    ///
    /// Routing follows `ClaudeKeyRouter.chatContexts`, as `ClaudeKeymap.matcher(contexts:)` orders it. The menu lists
    /// fast mode with the settings, cycle mode and thinking with the modes, the TUI-only actions, then every
    /// `command:<name>` binding of the config other than `command:effort`, which labels the effort setting.
    public init(claude keymap: ClaudeKeymap) {
        let contexts = ClaudeKeyRouter.chatContexts
        func binding(_ claude: ClaudeKeyBinding) -> AgentKeyBinding {
            AgentKeyBinding(
                context: claude.context.rawValue, sequence: claude.sequence, name: claude.action.rawValue,
                action: ClaudeKeyRouter.action(claude.action), isActive: contexts.contains(claude.context)
            )
        }
        let routing = contexts.flatMap { context in keymap.bindings.filter { $0.context == context } }
        var seen: Set<ClaudeKeyAction> = [.command("effort")]
        let commands = keymap.bindings.map(\.action).filter { action in
            action.commandName.map { !$0.isEmpty } == true && seen.insert(action).inserted
        }
        let items: [(String, ClaudeKeyAction, MenuSection)] = [
            ("Toggle Fast Mode", .fastMode, .settings),
            ("Cycle Permission Mode", .cycleMode, .modes),
            ("Toggle Thinking", .thinkingToggle, .modes),
            ("Edit Prompt in External Editor", .externalEditor, .actions),
            ("Move Task to Background", .taskBackground, .actions),
            ("Stop Background Agents", .killAgents, .actions),
        ] + commands.map { ("/\($0.commandName ?? "")", $0, .commands) }
        self.init(
            bindings: keymap.bindings.map(binding),
            routing: routing.map(binding),
            chordTimeout: ClaudeKeymap.chordTimeout,
            menuItems: items.map {
                MenuItem(title: $0.0, name: $0.1.rawValue, action: ClaudeKeyRouter.action($0.1), section: $0.2)
            },
            settingShortcuts: [.model: ClaudeKeyAction.modelPicker.rawValue, .effort: ClaudeKeyAction.command("effort").rawValue],
            configPath: "~/.claude/keybindings.json",
            issues: keymap.issues
        )
    }
}

/// `AgentKeymapSource` over a `ClaudeKeymapSource`: each Claude Code keymap in its agent-neutral form.
public struct ClaudeAgentKeymapSource: AgentKeymapSource {
    public let claude: any ClaudeKeymapSource

    public init(_ claude: any ClaudeKeymapSource) {
        self.claude = claude
    }

    public var defaults: AgentKeymap { AgentKeymap(claude: .defaults) }

    public func keymaps() -> AsyncThrowingStream<AgentKeymap, Error> {
        let keymaps = claude.keymaps()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await keymap in keymaps { continuation.yield(AgentKeymap(claude: keymap)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
