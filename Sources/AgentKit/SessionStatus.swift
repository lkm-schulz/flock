import Foundation

/// Identity of a session setting. `model`, `effort` and `mode` are the settings the statusline and the chat controls
/// show as menus; agents add their own (Codex `collaboration` for plan mode, `sandbox`).
public struct AgentSettingID: RawRepresentable, Sendable, Hashable, Codable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let model: AgentSettingID = "model"
    public static let fastMode: AgentSettingID = "fast-mode"
    /// Reasoning effort.
    public static let effort: AgentSettingID = "effort"
    /// Permission or approval mode (Claude Code permission mode, Codex approval and sandbox preset).
    public static let mode: AgentSettingID = "mode"
}

/// What a setting value means for the user, so the UI can mark it (a symbol per style) without knowing agent values.
/// Agent-neutral: each agent maps its own values; values without a matching meaning use `standard`.
public enum SettingStyle: Sendable, Hashable, Codable, CaseIterable {
    case standard
    /// File edits run without asking (Claude Code `acceptEdits`).
    case autoEdit
    /// The agent plans and changes nothing until the plan is approved.
    case plan
    /// A classifier or policy decides what runs without asking (Claude Code `auto`).
    case automatic
    /// Tools that would ask are denied without asking (Claude Code `dontAsk`).
    case denyUnapproved
    /// Everything runs without asking (Claude Code `bypassPermissions`, Codex full access).
    case unrestricted
    /// The agent may read but not change anything (Codex read-only).
    case readOnly
}

/// One value a setting can take, as the agent offers it at runtime.
public struct SettingOption: Identifiable, Sendable, Hashable, Codable {
    /// Value the agent accepts (`AgentSession.setSetting`), e.g. `opus`, `high`, `acceptEdits`.
    public var id: String
    /// Menu title.
    public var label: String
    /// Secondary menu text, e.g. the model description.
    public var detail: String?
    /// Meaning of the value; `standard` unless the agent maps it to another style.
    public var style: SettingStyle
    /// Label where space is short (the status line), e.g. `Ask` for `Ask Before Edits`; nil uses `label`.
    public var shortLabel: String?
    /// The menu offers the option; false for a value the session can be in that the user cannot choose from the app
    /// (Claude Code `dontAsk`, set only by flag or settings), so the status line still shows its label and style.
    public var isSelectable: Bool
    /// The menu offers the option in an Other submenu below the primary options, e.g. a model the agent lists as
    /// superseded (Claude Code `overflow`).
    public var isSecondary: Bool

    public init(
        id: String, label: String, detail: String? = nil, style: SettingStyle = .standard, shortLabel: String? = nil,
        isSelectable: Bool = true, isSecondary: Bool = false
    ) {
        self.id = id
        self.label = label
        self.detail = detail
        self.style = style
        self.shortLabel = shortLabel
        self.isSelectable = isSelectable
        self.isSecondary = isSecondary
    }

    private enum CodingKeys: String, CodingKey { case id, label, detail, style, shortLabel, isSelectable, isSecondary }

    /// `isSecondary` absent (encoded by a `flockd` built before the field) decodes as false.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id), label: try container.decode(String.self, forKey: .label),
            detail: try container.decodeIfPresent(String.self, forKey: .detail),
            style: try container.decode(SettingStyle.self, forKey: .style),
            shortLabel: try container.decodeIfPresent(String.self, forKey: .shortLabel),
            isSelectable: try container.decode(Bool.self, forKey: .isSelectable),
            isSecondary: try container.decodeIfPresent(Bool.self, forKey: .isSecondary) ?? false
        )
    }
}

/// A session setting with its options. Options come from the agent at runtime (Codex `model/list`, Claude Code
/// known values), never from a shared enum, so each agent offers its own models, efforts and modes.
public struct AgentSetting: Identifiable, Sendable, Hashable, Codable {
    public var id: AgentSettingID
    /// Menu label, e.g. `Model`, `Effort`, `Mode`.
    public var label: String
    /// Known values in menu order, including values the menu does not offer (`SettingOption.isSelectable`); empty when
    /// the agent accepts free text only (a model name).
    public var options: [SettingOption]
    /// Id of the current value; nil while unknown. May name a value outside `options` (a model set elsewhere).
    public var current: String?
    /// Label of the current value as the agent shows it; falls back to the option label.
    public var currentLabel: String?
    /// The session accepts `setSetting` for this setting; false shows the value without a menu.
    public var isEditable: Bool
    /// Nil when the agent does not report whether a change can invalidate the prompt cache.
    public var mayInvalidatePromptCache: Bool?

    public init(
        id: AgentSettingID, label: String, options: [SettingOption] = [], current: String? = nil,
        currentLabel: String? = nil, isEditable: Bool = true, mayInvalidatePromptCache: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.options = options
        self.current = current
        self.currentLabel = currentLabel
        self.isEditable = isEditable
        self.mayInvalidatePromptCache = mayInvalidatePromptCache
    }

    /// Label for `current`: `currentLabel`, else the option label, else the raw id.
    public var displayValue: String? {
        currentLabel ?? currentOption?.label ?? current
    }

    /// The option `current` names; nil while unknown or outside `options`.
    public var currentOption: SettingOption? { options.first { $0.id == current } }

    /// Label for `current` where space is short: the `shortLabel` of the current option, else `displayValue`.
    public var compactValue: String? { currentOption?.shortLabel ?? displayValue }
}

/// Usage of one rate-limit window of the account.
public struct RateLimit: Sendable, Hashable, Codable {
    /// Window length; 300 for the 5-hour window, 10080 for the weekly one; nil when the agent reports none.
    public var windowMinutes: Int?
    public var usage: RateLimitWindow

    public init(windowMinutes: Int?, usage: RateLimitWindow) {
        self.windowMinutes = windowMinutes
        self.usage = usage
    }

    public static let fiveHours = 300
    public static let sevenDays = 10080
}

/// Status of one agent session for the statusline and the chat controls. Every field is optional: agents report
/// different subsets, and report them late. Widgets without a value hide.
public struct SessionStatus: Sendable, Hashable, Codable {
    /// Model, effort, mode and agent-specific settings, in menu order.
    public var settings: [AgentSetting]
    /// Session id as the agent shows it (Claude Code session UUID, Codex thread id).
    public var sessionID: String?
    public var sessionName: String?
    /// Used share of the context window, 0 to 100.
    public var contextUsedPercentage: Double?
    /// Remaining share of the context window, 0 to 100, when the agent reports it apart from the used share; nil
    /// leaves the remaining share to `100 - contextUsedPercentage`.
    public var contextRemainingPercentage: Double?
    public var contextWindowSize: Int?
    /// ID of the model `contextTokens` and `contextWindowSize` belong to, when it can differ from the current model
    /// setting; nil when the agent doesn't tell the two apart.
    public var contextModel: String?
    /// Tokens in the context after the latest request.
    public var contextTokens: Int?
    /// Session totals.
    public var inputTokens: Int?
    public var cachedInputTokens: Int?
    public var outputTokens: Int?
    public var reasoningOutputTokens: Int?
    public var costUSD: Double?
    /// Session wall-clock duration.
    public var durationMilliseconds: Int?
    public var apiDurationMilliseconds: Int?
    public var linesAdded: Int?
    public var linesRemoved: Int?
    /// The session default stays independent of individual tool locations.
    public var currentDirectory: String?
    public private(set) var recentDirectories: [String]?
    public var projectDirectory: String?
    public var addedDirectories: [String]?
    public var worktree: String?
    public var repository: RepositoryIdentity?
    public var pullRequest: PullRequestInfo?
    public var git: GitStatus?
    public var rateLimits: [RateLimit]
    public var spendLimit: SpendLimit?
    /// Plan of the account, e.g. `pro`, `plus`.
    public var planType: String?
    /// End of the last turn, or last agent output while waiting for permission.
    /// Without recorded output, the approval request time starts the timer.
    public var idleSince: Date?
    /// Agent version.
    public var version: String?
    /// Main agent phase from the state of the agent itself (Codex: thread status and turns of the thread and its
    /// subagent threads); nil while the session reports none, which leaves the phase to the Herdr agent status
    /// (`AgentPhase.init`). A session that reports a phase reports it in every status once known.
    public var phase: AgentPhase?
    /// Fast mode of the model is on; `AgentKeyAction.toggleFastMode` switches it.
    public var fastMode: Bool?
    // Values that today only Claude Code reports. Each is a generic statusline value (an app-owned widget shows it,
    // hidden while nil), not a Claude Code type, so another integration fills the same field when its agent reports
    // the concept; an integration never reads a field it does not fill.
    /// Name of the agent persona the session runs as (Claude Code `--agent`).
    public var agentName: String?
    /// Response style the agent applies (Claude Code output style).
    public var outputStyle: String?
    /// Editor mode of the agent prompt (`NORMAL`, `INSERT`), for agents with modal prompt editing.
    public var vimMode: String?
    /// Extended reasoning is on for the next turn.
    public var thinkingEnabled: Bool?
    /// Prompt cache state of the latest request.
    public var promptCache: PromptCache?
    /// The context of the latest request crossed the long-context threshold (200k tokens), where models price higher.
    public var exceeds200kTokens: Bool?
    /// Setting changes to show in the transcript (`ConversationTurns.blocks`), oldest first; nil when the integration
    /// records none.
    public var settingChanges: [SettingChange]?
    /// When the agent reported these values.
    public var capturedAt: Date

    public init(settings: [AgentSetting] = [], rateLimits: [RateLimit] = [], capturedAt: Date = Date()) {
        self.settings = settings
        self.rateLimits = rateLimits
        self.capturedAt = capturedAt
    }

    public mutating func clearActivity() { recentDirectories = nil }

    public mutating func recordActivity(directory: String) {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0), recentDirectories?.first != directory else { return }
        var directories = recentDirectories ?? []
        directories.removeAll { $0 == directory }
        directories.insert(directory, at: 0)
        recentDirectories = Array(directories.prefix(32))
    }

    public func setting(_ id: AgentSettingID) -> AgentSetting? { settings.first { $0.id == id } }

    /// Settings other than model, effort, Fast Mode, and permission mode, in menu order (Codex `collaboration`).
    /// The status line offers these with the mode, since no widget of their own exists.
    public var additionalSettings: [AgentSetting] {
        settings.filter { $0.id != .model && $0.id != .effort && $0.id != .mode && $0.id != .fastMode }
    }

    /// Usage of the window with this length.
    public func rateLimit(windowMinutes: Int) -> RateLimitWindow? {
        rateLimits.first { $0.windowMinutes == windowMinutes }?.usage
    }
}
