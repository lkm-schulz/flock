import AgentKit
import Foundation

extension PermissionMode {
    /// Display name, as menus and the status line show the mode.
    public var title: String {
        switch self {
        case .default: "Ask Before Edits"
        case .acceptEdits: "Accept Edits"
        case .plan: "Plan"
        case .auto: "Auto"
        case .dontAsk: "Don't Ask"
        case .bypassPermissions: "Bypass Permissions"
        }
    }

    /// Label of the status line: `title`, except "Ask" for `default` and "Bypass" for `bypassPermissions`. The mode
    /// label sets the width of the status row, which must fit the chat minimum width.
    public var shortTitle: String {
        switch self {
        case .default: "Ask"
        case .bypassPermissions: "Bypass"
        default: title
        }
    }
}
extension PermissionMode {
    /// Neutral meaning of the mode for the chat controls.
    public var style: SettingStyle {
        switch self {
        case .default: .standard
        case .acceptEdits: .autoEdit
        case .plan: .plan
        case .auto: .automatic
        case .dontAsk: .denyUnapproved
        case .bypassPermissions: .unrestricted
        }
    }

    /// Modes Shift+Tab reaches, in menu order; `dontAsk` is never part of the cycle.
    public static let selectable: [PermissionMode] = [.default, .acceptEdits, .plan, .auto, .bypassPermissions]
}

/// Claude Code model, effort and permission mode as `AgentSetting`s, and the statusline JSON as `SessionStatus`. Pure.
///
/// Contract:
/// - Settings in the order model, effort, mode; option ids are the values `/model`, `/effort` and the permission mode
///   accept.
/// - Model options are the aliases `/model` accepts (a caller with the model list of Claude Code replaces them);
///   `current` is the model id, `currentLabel` the display name (else `modelName(of:)`), so the menu marks no alias.
/// - Effort options are every `Effort`, label capitalized, short label the raw value.
/// - Mode options are every `PermissionMode` with `title`, `shortTitle` and `style`; `dontAsk` is not selectable.
public enum ClaudeSettings {
    /// Aliases `/model` accepts; Claude Code resolves each to the current model of that family.
    public static let models: [(alias: String, title: String)] = [
        ("default", "Default"), ("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"),
        ("opusplan", "Opus for Planning, Sonnet Otherwise"),
    ]

    /// Name of a Claude model id as Claude Code shows it: the entry of `names` (display names by model id, from Claude
    /// Code) for the id without its context suffix, else derived from the id: `claude-opus-5-5` reads `Opus 5.5`,
    /// `claude-haiku-4-5-20251001` reads `Haiku 4.5`, `claude-3-5-sonnet-20241022` reads `Sonnet 3.5`. The suffix
    /// `[1m]` appends ` (1M context)`, as in the statusline `display_name`. Ids of no known form stay unchanged.
    public static func modelName(of id: String, names: [String: String] = [:]) -> String {
        let parts = id.split(separator: "[", maxSplits: 1)
        let base = baseModel(id)
        let suffix = parts.count > 1 ? parts[1] : nil
        guard suffix == nil || suffix == "1m]", let name = names[base] ?? derivedName(of: base) else { return id }
        return suffix == nil ? name : "\(name) (1M context)"
    }

    /// Model ID without the context suffix: `claude-opus-5-5[1m]` gives `claude-opus-5-5`.
    package static func baseModel(_ id: String) -> String { id.prefix { $0 != "[" }.description }

    private static func derivedName(of id: String) -> String? {
        guard id.hasPrefix("claude-") else { return nil }
        var family: Substring?
        var version: [Substring] = []
        for part in id.dropFirst("claude-".count).split(separator: "-") {
            if part.allSatisfy(\.isLetter), family == nil {
                family = part
            } else if part.allSatisfy(\.isNumber), part.count < 8 {
                version.append(part)
            } else if !(part.allSatisfy(\.isNumber) && part.count == 8) {
                return nil
            }
        }
        guard let family else { return nil }
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return version.isEmpty ? name : "\(name) \(version.joined(separator: "."))"
    }

    public static func settings(
        modelID: String?, modelDisplayName: String?, effort: Effort?, mode: PermissionMode?
    ) -> [AgentSetting] {
        [
            AgentSetting(
                id: .model, label: "Model", options: models.map { SettingOption(id: $0.alias, label: $0.title) },
                current: modelID, currentLabel: modelDisplayName ?? modelID.map { modelName(of: $0) }
            ),
            AgentSetting(
                id: .effort, label: "Effort",
                options: Effort.allCases.map { SettingOption(id: $0.rawValue, label: $0.rawValue.capitalized, shortLabel: $0.rawValue) },
                current: effort?.rawValue, mayInvalidatePromptCache: true
            ),
            AgentSetting(
                id: .mode, label: "Permission Mode",
                options: (PermissionMode.selectable + [.dontAsk]).map { mode in
                    SettingOption(
                        id: mode.rawValue, label: mode.title, style: mode.style, shortLabel: mode.shortTitle,
                        isSelectable: mode != .dontAsk
                    )
                },
                current: mode?.rawValue
            ),
        ]
    }

    /// `snapshot` (nil before Claude Code first ran the statusline command) completed from the transcript: model and
    /// effort when the statusline JSON lacks them, and the permission mode, which it never carries.
    public static func sessionStatus(
        _ snapshot: StatusSnapshot?, transcriptModel: String?, transcriptEffort: Effort?, mode: PermissionMode?
    ) -> SessionStatus {
        let snapshot = snapshot ?? StatusSnapshot()
        let hasModel = snapshot.modelID != nil || snapshot.modelDisplayName != nil
        var status = SessionStatus(
            settings: settings(
                modelID: hasModel ? snapshot.modelID : transcriptModel, modelDisplayName: snapshot.modelDisplayName,
                effort: snapshot.effort ?? transcriptEffort, mode: mode
            ),
            rateLimits: [
                snapshot.fiveHourLimit.map { RateLimit(windowMinutes: RateLimit.fiveHours, usage: $0) },
                snapshot.sevenDayLimit.map { RateLimit(windowMinutes: RateLimit.sevenDays, usage: $0) },
            ].compactMap(\.self),
            capturedAt: snapshot.capturedAt
        )
        status.sessionID = snapshot.sessionID?.rawValue
        status.sessionName = snapshot.sessionName
        status.contextUsedPercentage = snapshot.contextUsedPercentage
        status.contextRemainingPercentage = snapshot.contextRemainingPercentage
        status.contextWindowSize = snapshot.contextWindowSize
        status.contextTokens = snapshot.contextTokens
        status.inputTokens = snapshot.inputTokens
        status.outputTokens = snapshot.outputTokens
        status.costUSD = snapshot.costUSD
        status.durationMilliseconds = snapshot.durationMilliseconds
        status.apiDurationMilliseconds = snapshot.apiDurationMilliseconds
        status.linesAdded = snapshot.linesAdded
        status.linesRemoved = snapshot.linesRemoved
        status.currentDirectory = snapshot.currentDirectory
        status.projectDirectory = snapshot.projectDirectory
        status.addedDirectories = snapshot.addedDirectories
        status.worktree = snapshot.worktree
        status.repository = snapshot.repository
        status.pullRequest = snapshot.pullRequest
        status.git = snapshot.git
        status.spendLimit = snapshot.spendLimit
        status.version = snapshot.version
        status.agentName = snapshot.agentName
        status.outputStyle = snapshot.outputStyle
        status.vimMode = snapshot.vimMode
        status.fastMode = snapshot.fastMode
        status.thinkingEnabled = snapshot.thinkingEnabled
        status.promptCache = snapshot.promptCache
        status.exceeds200kTokens = snapshot.exceeds200kTokens
        return status
    }
}
