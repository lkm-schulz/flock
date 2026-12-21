import AgentKit
import Foundation

/// One value the status line can show. Raw values are the names in `statusline.json`.
/// Every value of the Claude Code statusline JSON has a widget, except `prompt_id`, `transcript_path` and prompt cache
/// miss statistics; git widgets come from `GitStatus`, the permission mode from the transcript.
public enum StatuslineWidget: String, Sendable, Hashable, Codable, CaseIterable {
    case model
    case effort
    case permissionMode = "permission-mode"
    case thinking
    case fastMode = "fast-mode"
    /// Tokens in the context after the latest request.
    case contextTokens = "context-tokens"
    case contextUsed = "context-used"
    case contextRemaining = "context-remaining"
    case contextWindow = "context-window"
    case inputTokens = "input-tokens"
    case outputTokens = "output-tokens"
    /// Shown only while the latest response exceeded 200k tokens.
    case over200k = "over-200k"
    case cost
    case sessionDuration = "session-duration"
    case apiDuration = "api-duration"
    case linesChanged = "lines-changed"
    /// Countdown to prompt cache expiry, or elapsed idle time when expiry is unknown.
    case cacheTimer = "cache-timer"
    case cacheHitRatio = "cache-hit-ratio"
    /// Five-hour and seven-day use with their pace (`UsagePace`); the status bar draws it as a meter.
    case usage
    case fiveHourUsage = "five-hour-usage"
    case fiveHourReset = "five-hour-reset"
    case sevenDayUsage = "seven-day-usage"
    case sevenDayReset = "seven-day-reset"
    case spendLimit = "spend-limit"
    case gitBranch = "git-branch"
    /// `!` conflicts, `+` staged, `*` unstaged, `?` untracked; hidden when the tree is clean.
    case gitStatus = "git-status"
    case gitAheadBehind = "git-ahead-behind"
    case repository
    case worktree
    case pullRequest = "pull-request"
    case directory
    case projectDirectory = "project-directory"
    case addedDirectories = "added-directories"
    case sessionName = "session-name"
    case sessionID = "session-id"
    case agent
    case version
    case outputStyle = "output-style"
    case vimMode = "vim-mode"
    /// Literal text of the item (`StatuslineItem.text`).
    case text

    /// Widgets a layout lists once each; `text` items are added by the user.
    public static let catalog: [StatuslineWidget] = allCases.filter { $0 != .text }

    /// Text shown while a widget that doubles as a control has no value, so its menu stays reachable; nil when the
    /// agent of `status` has no such setting or the setting is not editable, since the menu would offer nothing.
    public func placeholder(in status: SessionStatus) -> String? {
        let control: (setting: AgentSettingID, text: String)? = switch self {
        case .model: (.model, "Model")
        case .effort: (.effort, "Effort")
        case .permissionMode: (.mode, "Mode")
        default: nil
        }
        guard let control, status.setting(control.setting)?.isEditable == true else { return nil }
        return control.text
    }

    /// Formatted value for `status` at `now`; nil when `status` lacks the value or the widget shows nothing
    /// (clean tree, fast mode off, `text`).
    public func value(in status: SessionStatus, now: Date = Date()) -> String? {
        typealias F = StatuslineFormat
        switch self {
        case .model:
            // Drops a trailing parenthesised suffix, e.g. `Opus 4.5 (1M context)`.
            guard let name = status.setting(.model)?.displayValue else { return nil }
            return name.replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression)
        case .effort: return status.setting(.effort)?.compactValue
        case .permissionMode:
            // Additional settings show only while set to a value with a meaning, e.g. Codex `Plan`.
            let parts = [status.setting(.mode)?.compactValue]
                + status.additionalSettings.map { $0.currentOption.flatMap { $0.style == .standard ? nil : $0.shortLabel ?? $0.label } }
            let shown = parts.compactMap(\.self)
            return shown.isEmpty ? nil : shown.joined(separator: " \u{00B7} ")
        case .thinking: return status.thinkingEnabled.map { $0 ? "thinking" : "no thinking" }
        case .fastMode: return status.fastMode == true ? "fast" : nil
        case .contextTokens: return status.contextTokens.map(F.tokens)
        case .contextUsed: return status.contextUsedPercentage.map(F.percent)
        case .contextRemaining:
            return (status.contextRemainingPercentage ?? status.contextUsedPercentage.map { 100 - $0 })
                .map { F.percent($0) + " left" }
        case .contextWindow: return status.contextWindowSize.map(F.tokens)
        case .inputTokens: return status.inputTokens.map { "in " + F.tokens($0) }
        case .outputTokens: return status.outputTokens.map { "out " + F.tokens($0) }
        case .over200k: return status.exceeds200kTokens == true ? ">200k" : nil
        case .cost: return status.costUSD.map(F.dollars)
        case .sessionDuration: return status.durationMilliseconds.map(F.duration)
        case .apiDuration: return status.apiDurationMilliseconds.map { "API " + F.duration($0) }
        case .linesChanged:
            guard let added = status.linesAdded, let removed = status.linesRemoved, added + removed > 0 else { return nil }
            return "+\(added) \u{2212}\(removed)"
        case .cacheTimer:
            if let expiry = status.promptCache?.expiresAt { return F.countdown(expiry.timeIntervalSince(now)) }
            return status.idleSince.map { "idle " + F.duration(Int(max(0, now.timeIntervalSince($0)) * 1000)) }
        case .cacheHitRatio: return status.promptCache?.hitRatio.map { F.percent($0 * 100) + " cached" }
        case .usage:
            let paces = UsagePace.all(in: status, now: now)
            guard !paces.isEmpty else { return nil }
            return paces.map { ($0.window == .fiveHour ? "5h " : "7d ") + F.percent($0.used) }.joined(separator: ", ")
        case .fiveHourUsage: return status.rateLimit(windowMinutes: RateLimit.fiveHours)?.usedPercentage.map { "5h " + F.percent($0) }
        case .fiveHourReset: return status.rateLimit(windowMinutes: RateLimit.fiveHours)?.resetsAt.map { "5h resets " + F.countdown($0.timeIntervalSince(now)) }
        case .sevenDayUsage: return status.rateLimit(windowMinutes: RateLimit.sevenDays)?.usedPercentage.map { "7d " + F.percent($0) }
        case .sevenDayReset: return status.rateLimit(windowMinutes: RateLimit.sevenDays)?.resetsAt.map { "7d resets " + F.countdown($0.timeIntervalSince(now)) }
        case .spendLimit:
            guard let limit = status.spendLimit else { return nil }
            if let used = limit.usedUSD, let total = limit.limitUSD { return F.dollars(used) + " of " + F.dollars(total) }
            return limit.usedPercentage.map { "spend " + F.percent($0) }
        case .gitBranch: return status.git?.branch
        case .gitStatus:
            guard let git = status.git, git.isDirty else { return nil }
            return (git.hasConflicts ? "!" : "") + (git.hasStaged ? "+" : "") + (git.hasUnstaged ? "*" : "")
                + (git.hasUntracked ? "?" : "")
        case .gitAheadBehind:
            guard let git = status.git, git.ahead > 0 || git.behind > 0 else { return nil }
            return [git.ahead > 0 ? "\u{2191}\(git.ahead)" : nil, git.behind > 0 ? "\u{2193}\(git.behind)" : nil]
                .compactMap(\.self).joined(separator: " ")
        case .repository:
            guard let repo = status.repository else { return nil }
            return repo.owner.map { "\($0)/\(repo.name)" } ?? repo.name
        case .worktree: return status.worktree
        case .pullRequest:
            guard let pr = status.pullRequest else { return nil }
            let number = (pr.isMergeRequest ? "!" : "#") + String(pr.number)
            return pr.reviewState.map { "\(number) \($0.replacingOccurrences(of: "_", with: " "))" } ?? number
        case .directory: return status.currentDirectory.map(F.lastComponent)
        case .projectDirectory: return status.projectDirectory.map(F.lastComponent)
        case .addedDirectories:
            guard let count = status.addedDirectories?.count, count > 0 else { return nil }
            return count == 1 ? "+1 dir" : "+\(count) dirs"
        case .sessionName: return status.sessionName
        case .sessionID: return status.sessionID.map { String($0.prefix(8)) }
        case .agent: return status.agentName
        case .version: return status.version.map { "v" + $0 }
        case .outputStyle: return status.outputStyle
        case .vimMode: return status.vimMode
        case .text: return nil
        }
    }

    /// Instant the widget counts down to: cache expiry, limit reset; nil for other widgets and when `status` lacks it.
    public func countdownDeadline(in status: SessionStatus) -> Date? {
        switch self {
        case .cacheTimer: status.promptCache?.expiresAt
        case .fiveHourReset: status.rateLimit(windowMinutes: RateLimit.fiveHours)?.resetsAt
        case .sevenDayReset: status.rateLimit(windowMinutes: RateLimit.sevenDays)?.resetsAt
        default: nil
        }
    }

    /// Urgency of the value: context and limits by percentage, usage also by pace (by the working time of `schedule`
    /// when given), an expired cache as a warning.
    public func level(in status: SessionStatus, now: Date = Date(), schedule: WorkSchedule? = nil) -> StatuslineLevel {
        typealias P = UsagePace
        func level(_ value: Double?, warning: Double, critical: Double) -> StatuslineLevel {
            guard let value else { return .normal }
            return value >= critical ? .critical : value >= warning ? .warning : .normal
        }
        switch self {
        case .contextTokens, .contextUsed, .contextRemaining:
            return level(status.contextUsedPercentage, warning: 70, critical: 90)
        case .usage: return UsagePace.all(in: status, now: now, schedule: schedule).map(\.level).max() ?? .normal
        case .fiveHourUsage, .fiveHourReset: return level(status.rateLimit(windowMinutes: RateLimit.fiveHours)?.usedPercentage, warning: P.warningLevel, critical: P.criticalLevel)
        case .sevenDayUsage, .sevenDayReset: return level(status.rateLimit(windowMinutes: RateLimit.sevenDays)?.usedPercentage, warning: P.warningLevel, critical: P.criticalLevel)
        case .spendLimit: return level(status.spendLimit?.usedPercentage, warning: P.warningLevel, critical: P.criticalLevel)
        case .cacheTimer:
            guard let expiresAt = status.promptCache?.expiresAt else { return .normal }
            return expiresAt <= now ? .warning : .normal
        case .gitStatus: return status.git?.hasConflicts == true ? .warning : .normal
        default: return .normal
        }
    }
}

/// Urgency of a status line value, ordered by severity.
public enum StatuslineLevel: Int, Sendable, Hashable, Comparable {
    case normal, warning, critical

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Number formats of the status line.
public enum StatuslineFormat {
    /// `950`, `18k`, `18.6k`, `1.2M`.
    public static func tokens(_ count: Int) -> String {
        func magnitude(_ value: Double) -> String {
            let text = String(format: "%.1f", value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
        if Double(count) >= 1e6 - 50 { return magnitude(Double(count) / 1e6) + "M" }
        if count >= 1000 { return magnitude(Double(count) / 1000) + "k" }
        return String(count)
    }

    /// Whole percent: `15%`.
    public static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    /// `$0.17`, `$33.37`.
    public static func dollars(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }

    /// Elapsed time in minutes: `<1m`, `5m`, `2h`, `2h 15m`, `3d 4h`.
    public static func duration(_ milliseconds: Int) -> String {
        let minutes = max(0, milliseconds) / 60_000
        guard minutes >= 1 else { return "<1m" }
        let hours = minutes / 60, days = hours / 24
        if days > 0 { return hours % 24 == 0 ? "\(days)d" : "\(days)d \(hours % 24)h" }
        if hours == 0 { return "\(minutes)m" }
        return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m"
    }

    /// Time left: seconds only in the last minute (`45s`), else as `duration`; `cold` once expired.
    public static func countdown(_ remaining: TimeInterval) -> String {
        guard remaining > 0 else { return "cold" }
        if remaining < 60 { return "\(Int(remaining))s" }
        return duration(Int(remaining * 1000))
    }

    /// First instant after `now` at which `countdown` to `deadline` can show different text (next second in the last
    /// minute, else next minute), plus a margin of 0.05 s so a view rendering at that instant already shows the new
    /// text; nil once the countdown shows `cold`.
    public static func nextCountdownChange(to deadline: Date, after now: Date) -> Date? {
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        // `countdown` text is constant while the remaining time stays in [k * unit, (k + 1) * unit).
        let unit: TimeInterval = remaining < 60 ? 1 : 60
        let boundary = (remaining / unit).rounded(.down) * unit
        return deadline.addingTimeInterval(0.05 - boundary)
    }

    /// Last path component; `/` stays `/`.
    static func lastComponent(_ path: String) -> String {
        let name = URL(filePath: path).lastPathComponent
        return name.isEmpty ? path : name
    }
}
