import Foundation
import KeymapKit

/// A session menu of the chat status line that a key binding or the agent menu can open.
public enum ChatMenu: Sendable, Hashable {
    case model, effort, mode
}

/// A scroll of the chat transcript that a key binding asked for.
public enum ChatScroll: Sendable, Hashable {
    case lineUp, lineDown, halfPageUp, halfPageDown, pageUp, pageDown, top, bottom
}

/// What an agent key binding does in a chat split. The integration maps the actions of its own keymap to these
/// (`AgentKeymap`); the chat runs them without knowing the agent.
public enum AgentKeyAction: Sendable, Hashable {
    /// Opens the menu of a status line control.
    case openMenu(ChatMenu)
    /// Toggles fast mode (`SessionStatus.fastMode`) with the slash command `/fast`.
    case toggleFastMode
    /// Runs the slash command `/<name>`.
    case slashCommand(String)
    /// Edits the draft in an external editor.
    case externalEditor
    /// Recalls an earlier (-1) or later (+1) prompt into the draft.
    case history(offset: Int)
    /// Scrolls the transcript.
    case scroll(ChatScroll)
    /// Sends the pressed sequence to the pane and shows the mode the pane shows after it (`AgentSession.cycleMode`).
    case cycleMode
    /// Ctrl+C semantics: stops the running turn, clears the draft, or quits the agent on a double press
    /// (`AgentIntegration.terminalExitKeys`).
    case interrupt
    /// Ctrl+D semantics: with an empty draft, quits the agent on a double press (`AgentIntegration.terminalExitKeys`).
    case exit
    /// Stops the running turn; nothing while no turn runs. Never clears the draft, quits the agent, or sends keys to the
    /// pane (Codex `chat.interrupt_turn`).
    case interruptTurn
    /// Escape semantics: withdraws a prompt not yet answered, or opens the rewind picker on a double press; while a turn
    /// runs and the prompt lacks focus, `interruptTurn` (the focused prompt interrupts on Escape itself).
    case cancel
    /// Sends the queued prompts and the draft right away (Claude Code `chat:sendNow`): through
    /// `AgentSession.sendNow` with capability `sendNow`; else, with `terminalKeys` and a key sequence, the draft goes out
    /// as a prompt and the sequence (the send-now keys of the agent terminal) follows it to the pane while a turn runs.
    case sendNow
    case queueSubmit
    /// Sends the pressed sequence to the pane; the app has no native equivalent.
    case sendKeys

    /// Capabilities the session needs for the action to run; a session lacking one gets no route for the action.
    public var requiredCapabilities: AgentCapabilities {
        switch self {
        case .cycleMode: .cycleMode
        case .toggleFastMode, .slashCommand: .slashCommands
        case .sendKeys: .terminalKeys
        case .queueSubmit: .queuedPrompts
        case .interruptTurn: .interrupt
        case .openMenu, .externalEditor, .history, .scroll, .interrupt, .exit, .cancel, .sendNow: []
        }
    }

    /// The action sends the pressed sequence to the pane, so it needs a bound sequence.
    public var sendsPressedKeys: Bool { self == .cycleMode || self == .sendKeys }
}

/// One key sequence of an agent keymap.
public struct AgentKeyBinding: Sendable, Hashable {
    /// Context of the agent the binding belongs to, as the agent config names it (`Chat`, `Global`).
    public var context: String
    /// Normalized chords; more than one for a chord sequence.
    public var sequence: [KeyChord]
    /// Action as the agent config names it (`chat:cycleMode`); several bindings may share one name.
    public var name: String
    /// What the binding does in a chat split; nil when the key reaches the focused view unchanged (the prompt text view
    /// covers the action, or the action has no visible result in the app).
    public var action: AgentKeyAction?
    /// The context is active in a chat split, so the binding takes part in key routing.
    public var isActive: Bool

    public init(context: String, sequence: [KeyChord], name: String, action: AgentKeyAction?, isActive: Bool) {
        self.context = context
        self.sequence = sequence.map(\.normalized)
        self.name = name
        self.action = action
        self.isActive = isActive
    }
}

/// Agent key bindings mirrored by chat splits, in agent-neutral terms. Pure value.
///
/// Contract:
/// - `bindings` lists every binding of the agent config in config order, also inactive ones, for Settings.
/// - Routing uses the active bindings in `routing` order (most specific context first): a sequence bound earlier
///   shadows the same sequence later. A matched binding with a nil `action` still consumes its sequence.
/// - `action(named:capabilities:)` is the routing gate: the action of a name, nil when the name has no action or the
///   session lacks a capability of `AgentKeyAction.requiredCapabilities`.
public struct AgentKeymap: Sendable, Hashable {
    /// Placement of an agent menu item.
    public enum MenuSection: Sendable, Hashable {
        /// After the setting items (model, effort).
        case settings
        /// After the mode setting.
        case modes
        /// Agent actions after the settings.
        case actions
        /// Slash commands at the end.
        case commands
    }

    /// An item of the agent menu that runs a binding action, labelled with the shortcuts reaching it.
    public struct MenuItem: Sendable, Hashable {
        public var title: String
        /// `AgentKeyBinding.name` of the action, whose routing sequences label the item.
        public var name: String
        /// What the item runs; also set when no sequence binds the action.
        public var action: AgentKeyAction?
        public var section: MenuSection

        public init(title: String, name: String, action: AgentKeyAction?, section: MenuSection) {
            self.title = title
            self.name = name
            self.action = action
            self.section = section
        }
    }

    public var bindings: [AgentKeyBinding]
    /// Active bindings in routing order.
    public var routing: [AgentKeyBinding]
    /// Time the agent waits for the next keystroke of a chord sequence.
    public var chordTimeout: Duration
    public var menuItems: [MenuItem]
    /// Action names whose shortcuts label the "Choose <setting>…" item of a setting.
    public var settingShortcuts: [AgentSettingID: String]
    /// Config file of the agent keymap as the user edits it (`~/.claude/keybindings.json`).
    public var configPath: String
    /// Problems with the agent config, in the order found.
    public var issues: [KeymapDiagnostic]

    public init(
        bindings: [AgentKeyBinding] = [], routing: [AgentKeyBinding] = [], chordTimeout: Duration = .seconds(1),
        menuItems: [MenuItem] = [], settingShortcuts: [AgentSettingID: String] = [:], configPath: String = "",
        issues: [KeymapDiagnostic] = []
    ) {
        self.bindings = bindings
        self.routing = routing
        self.chordTimeout = chordTimeout
        self.menuItems = menuItems
        self.settingShortcuts = settingShortcuts
        self.configPath = configPath
        self.issues = issues
    }

    /// The first issue of severity `.error`: the config was not applied.
    public var error: KeymapDiagnostic? { issues.first { $0.severity == .error } }

    /// A matcher over the routing bindings; the target is the action name.
    public func matcher() -> ChordSequenceMatcher<String> {
        ChordSequenceMatcher(routing.map { ($0.sequence, $0.name) }, timeout: chordTimeout)
    }

    /// Routing sequences bound to `name`, in routing order.
    public func sequences(named name: String) -> [[KeyChord]] {
        routing.filter { $0.name == name }.map(\.sequence)
    }

    /// First routing sequence of a `.sendNow` binding without Command: the keys that make the agent terminal send now.
    public var sendNowSequence: [KeyChord]? {
        routing.first { $0.action == .sendNow && !$0.sequence.contains { $0.modifiers.contains(.cmd) } }?.sequence
    }

    /// The action `name` runs in a session with `capabilities` (contract above).
    public func action(named name: String, capabilities: AgentCapabilities) -> AgentKeyAction? {
        guard let action = (routing.first { $0.name == name } ?? bindings.first { $0.name == name })?.action,
              capabilities.isSuperset(of: action.requiredCapabilities)
        else { return nil }
        return action
    }
}

/// Current agent keymap with live updates.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `defaults` is the keymap of the built-in agent bindings; the chat uses it until `keymaps()` delivers.
/// - `keymaps()` returns a new stream per call. The first element is the current keymap; later elements follow changes
///   of the agent config, each complete. Config problems do not fail the stream: they appear in `AgentKeymap.issues`.
/// - The stream fails only when the config exists and cannot be read. Runs until the consumer cancels.
public protocol AgentKeymapSource: Sendable {
    var defaults: AgentKeymap { get }
    func keymaps() -> AsyncThrowingStream<AgentKeymap, Error>
}
