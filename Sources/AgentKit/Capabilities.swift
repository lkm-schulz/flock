import Foundation

/// What one agent session supports. The UI shows a control only when the session has its capability and never
/// branches on `AgentKind`.
public struct AgentCapabilities: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// `interrupt` stops the running turn.
    public static let interrupt = AgentCapabilities(rawValue: 1 << 0)
    /// `sendNow` sends the queued prompts and then a prompt right away: into the running turn, or as a new turn while
    /// none runs (Claude Code `chat:sendNow`; Codex `turn/steer`).
    public static let sendNow = AgentCapabilities(rawValue: 1 << 1)
    /// An explicitly queued prompt starts after the running turn ends. `discardQueuedPrompts`
    /// empties the queue. Agents that list their queue report it as `Conversation.queuedPrompts`.
    public static let queuedPrompts = AgentCapabilities(rawValue: 1 << 2)
    /// Prompts may carry image files.
    public static let imagesInPrompt = AgentCapabilities(rawValue: 1 << 3)
    /// `ConversationUpdate.appendText` delivers text before the item is final.
    public static let liveText = AgentCapabilities(rawValue: 1 << 4)
    /// `commands` lists slash commands and `run` runs them.
    public static let slashCommands = AgentCapabilities(rawValue: 1 << 5)
    /// The conversation reports subagents; `subagentConversation` reads their items.
    public static let subagents = AgentCapabilities(rawValue: 1 << 6)
    /// `message(_:toSubagent:)` reaches a running subagent.
    public static let subagentMessages = AgentCapabilities(rawValue: 1 << 7)
    /// The conversation reports background shells.
    public static let backgroundShells = AgentCapabilities(rawValue: 1 << 8)
    /// `rewind(beforePrompt:)` drops the conversation from a prompt on.
    public static let rewind = AgentCapabilities(rawValue: 1 << 9)
    /// `compact` compacts the context.
    public static let compaction = AgentCapabilities(rawValue: 1 << 10)
    /// The agent shows each request in its terminal as well; `RequestResponse.release` hands it back there.
    public static let releaseRequest = AgentCapabilities(rawValue: 1 << 11)
    /// Some commands open terminal dialogs the chat cannot show (`opensTerminalDialog`, `openTerminalDialog`), and
    /// the rewind picker opens in the terminal.
    public static let terminalDialogs = AgentCapabilities(rawValue: 1 << 12)
    /// The agent has a terminal prompt whose text the chat can take over (`terminalDraft`, `clearTerminalDraft`).
    public static let terminalInput = AgentCapabilities(rawValue: 1 << 13)
    /// `cycleMode(pressing:)` moves the mode on like the agent shortcut does.
    public static let cycleMode = AgentCapabilities(rawValue: 1 << 14)
    /// The agent terminal interprets keys the chat sends to its pane: `AgentKeyAction.sendKeys`, and the Ctrl+C and
    /// Ctrl+D presses the chat passes to the agent.
    public static let terminalKeys = AgentCapabilities(rawValue: 1 << 15)
    /// `stopBackgroundShell` and `stopBackgroundShells` stop running background shells.
    public static let stopBackgroundShells = AgentCapabilities(rawValue: 1 << 16)
    /// `interrupt(subagent:)` stops a running subagent, `stopShells(_:of:)` the commands it left running.
    public static let interruptSubagent = AgentCapabilities(rawValue: 1 << 17)
    /// The default delivery for a prompt without an explicit mode joins the running turn.
    public static let steer = AgentCapabilities(rawValue: 1 << 18)
    /// The chat can read a local Git diff from the session directory.
    public static let workspaceDiff = AgentCapabilities(rawValue: 1 << 19)
    /// Remove one queued prompt by client ID without interrupting the active turn.
    public static let recallQueued = AgentCapabilities(rawValue: 1 << 20)
    public static let fileRewind = AgentCapabilities(rawValue: 1 << 21)
    public static let shellCommand = AgentCapabilities(rawValue: 1 << 22)
}
