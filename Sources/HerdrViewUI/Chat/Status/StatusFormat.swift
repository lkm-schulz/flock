import AgentKit
import Foundation
import StatuslineKit

/// Status bar items: one per run of the layout (`StatuslineLayout.runs`), with icon, tooltip, urgency and the session
/// settings the item offers as a menu.
enum StatusFormat {
    struct Item: Hashable, Identifiable {
        /// Id of the first layout item of the run.
        var id: UUID
        /// SF Symbol name; nil when no item of the run shows an icon.
        var symbol: String?
        var text: String
        /// Tooltip.
        var help: String
        var level: StatuslineLevel = .normal
        /// Session settings the item offers as menu sections; empty for plain text.
        var controls: [Control] = []
        /// Opened on click when the item has no controls, e.g. the pull request.
        var link: URL?
        /// Windows of a run with the `usage` widget, drawn as a meter before `text`, which then holds only the text of
        /// the other items of the run; empty otherwise.
        var paces: [UsagePace] = []
        var isTimer = false
    }

    /// Session setting a status item doubles as a menu for.
    enum Control: Hashable {
        /// A session setting (`SessionStatus.settings`).
        case setting(AgentSettingID)
        /// Compact or clear the conversation; offered by the context items.
        case conversation
    }

    /// Status line at a reduced width: items in the line and items in its overflow menu, each in layout order.
    struct Row: Hashable {
        var shown: [Item]
        var dropped: [Item]

        /// Most urgent level among `dropped`, so the overflow button can keep a hidden warning visible.
        var droppedLevel: StatuslineLevel { dropped.map(\.level).max() ?? .normal }
    }

    /// Candidate rows from widest to narrowest. The first row shows every item. Each further row drops the next item
    /// from the end; items with controls and the first item never drop. Consecutive rows differ.
    static func rows(_ items: [Item]) -> [Row] {
        var rows: [Row] = []
        for count in (1...max(1, items.count)).reversed() {
            let kept = items.enumerated().map { $0.offset < count || !$0.element.controls.isEmpty }
            let row = Row(
                shown: zip(items, kept).filter(\.1).map(\.0),
                dropped: zip(items, kept).filter { !$0.1 }.map(\.0)
            )
            if row != rows.last { rows.append(row) }
        }
        return rows
    }

    /// Index into `rows` of the first row at most `available` points wide, else of the last row.
    /// A row is as wide as its shown items (`itemWidths`, by item id), `gap` between two shown items, and `overflow` (the
    /// overflow button with its leading spacing) when the row drops items.
    /// A row with an unmeasured item counts as fitting, so the full row shows until its items are measured.
    static func fittingRow(
        _ rows: [Row], itemWidths: [UUID: CGFloat], gap: CGFloat, overflow: CGFloat, available: CGFloat
    ) -> Int {
        rows.firstIndex { row in
            var width = CGFloat(max(0, row.shown.count - 1)) * gap + (row.dropped.isEmpty ? 0 : overflow)
            for item in row.shown {
                guard let itemWidth = itemWidths[item.id] else { return true }
                width += itemWidth
            }
            return width <= available
        } ?? max(0, rows.count - 1)
    }

    /// Items of `layout`; usage pace and level by the working time of `schedule` when given.
    static func items(
        _ status: SessionStatus, layout: StatuslineLayout, now: Date = Date(), schedule: WorkSchedule? = nil
    ) -> [Item] {
        layout.runs(for: status, now: now).map { run in
            let widgets = run.items.map(\.widget).filter { $0 != .text }
            let icon = run.items.first { $0.showsIcon && $0.widget != .text }?.widget
            let paces = widgets.contains(.usage) ? UsagePace.all(in: status, now: now, schedule: schedule) : []
            return Item(
                id: run.items[0].id,
                symbol: icon.map { symbol(of: $0, in: status) },
                text: paces.isEmpty ? run.text : text(of: run, without: .usage, in: status, now: now),
                help: widgets.map { help(of: $0, in: status, now: now, schedule: schedule) }.joined(separator: "; "),
                level: widgets.map { $0.level(in: status, now: now, schedule: schedule) }.max() ?? .normal,
                controls: widgets.flatMap { controls(of: $0, in: status) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
                link: widgets.contains(.pullRequest) ? status.pullRequest?.url : nil,
                paces: paces, isTimer: widgets == [.cacheTimer]
            )
        }
    }

    /// Text of `run` with the parts of `widget` left out, joined and trimmed like `StatuslineRun.text`.
    private static func text(of run: StatuslineRun, without widget: StatuslineWidget, in status: SessionStatus, now: Date) -> String {
        run.items.filter { $0.widget != widget }
            .map { $0.widget == .text ? $0.text : $0.widget.value(in: status, now: now) ?? $0.widget.placeholder(in: status) ?? "" }
            .joined().trimmingCharacters(in: .whitespaces)
    }

    /// Menu sections of `widget`; the permission mode also offers the additional settings of `status`.
    static func controls(of widget: StatuslineWidget, in status: SessionStatus) -> [Control] {
        switch widget {
        case .model: status.setting(.fastMode) == nil ? [.setting(.model)] : [.setting(.model), .setting(.fastMode)]
        case .effort: [.setting(.effort)]
        case .permissionMode: [.setting(.mode)] + status.additionalSettings.map { .setting($0.id) }
        case .contextTokens, .contextUsed, .contextRemaining, .contextWindow: [.conversation]
        default: []
        }
    }

    /// Symbol of `widget`; the permission mode shows the symbol of the first additional setting set to a value with a
    /// meaning (Codex `Plan`), else of the style of the current mode.
    static func symbol(of widget: StatuslineWidget, in status: SessionStatus) -> String {
        guard widget == .permissionMode else { return widget.symbol }
        let marked = status.additionalSettings.compactMap(\.currentOption).first { $0.style != .standard }
        if let style = (marked ?? status.setting(.mode)?.currentOption)?.style { return ChatControls.symbol(style) }
        return widget.symbol
    }

    private static func help(of widget: StatuslineWidget, in status: SessionStatus, now: Date, schedule: WorkSchedule?) -> String {
        switch widget {
        case .model: return status.setting(.model)?.current.map { "Model: \($0)" } ?? "Model"
        case .contextTokens, .contextUsed, .contextRemaining:
            let window = status.contextWindowSize.map { " of \(StatuslineFormat.tokens($0)) tokens" } ?? ""
            let used = status.contextUsedPercentage.map { ", \(StatuslineFormat.percent($0)) used" } ?? ""
            return "Context\(window)\(used)"
        case .cacheTimer:
            if let expiry = status.promptCache?.expiresAt {
                let remaining = expiry.timeIntervalSince(now)
                return remaining > 0 ? "Prompt cache expires in \(StatuslineFormat.countdown(remaining))" : "Prompt cache expired"
            }
            guard let since = status.idleSince else { return widget.title }
            let seconds = max(0, now.timeIntervalSince(since))
            let elapsed = seconds < 60 ? "less than a minute" : Duration.seconds(Int(seconds) / 60 * 60)
                .formatted(.units(allowed: [.days, .hours, .minutes], width: .wide))
            return "Idle for \(elapsed) since \(since.formatted(date: .abbreviated, time: .shortened))"
        case .gitStatus: return "Working tree: ! conflicts, + staged, * unstaged, ? untracked"
        case .directory: return status.currentDirectory ?? widget.title
        case .projectDirectory: return status.projectDirectory ?? widget.title
        case .addedDirectories: return status.addedDirectories?.joined(separator: ", ") ?? widget.title
        case .sessionID: return status.sessionID ?? widget.title
        case .pullRequest: return status.pullRequest?.url?.absoluteString ?? widget.title
        case .usage: return UsageText.summary(UsagePace.all(in: status, now: now, schedule: schedule))
        case .fiveHourUsage, .sevenDayUsage:
            let window = status.rateLimit(windowMinutes: widget == .fiveHourUsage ? RateLimit.fiveHours : RateLimit.sevenDays)
            let reset = window?.resetsAt.map { ", resets in \(StatuslineFormat.countdown($0.timeIntervalSince(now)))" } ?? ""
            return "\(widget.title)\(reset)"
        default: return widget.title
        }
    }

    /// Thinking and turn durations of the transcript: `45s`, `12m`, `1h 05m`, `3d`; negative durations count as zero.
    static func duration(_ milliseconds: Int) -> String { DurationText.compact(milliseconds) }
}

extension StatuslineWidget {
    /// Name in Settings and tooltips.
    var title: String {
        switch self {
        case .model: "Model"
        case .effort: "Effort"
        case .permissionMode: "Permission Mode"
        case .thinking: "Thinking"
        case .fastMode: "Fast Mode"
        case .contextTokens: "Context Tokens"
        case .contextUsed: "Context Used"
        case .contextRemaining: "Context Remaining"
        case .contextWindow: "Context Window"
        case .inputTokens: "Input Tokens"
        case .outputTokens: "Output Tokens"
        case .over200k: "Over 200k Tokens"
        case .cost: "Cost"
        case .sessionDuration: "Session Duration"
        case .apiDuration: "API Duration"
        case .linesChanged: "Lines Changed"
        case .cacheTimer: "Cache Timer"
        case .cacheHitRatio: "Cache Hit Ratio"
        case .usage: "Usage Meter"
        case .fiveHourUsage: "5-Hour Usage"
        case .fiveHourReset: "5-Hour Reset"
        case .sevenDayUsage: "7-Day Usage"
        case .sevenDayReset: "7-Day Reset"
        case .spendLimit: "Spend Limit"
        case .gitBranch: "Git Branch"
        case .gitStatus: "Git Status"
        case .gitAheadBehind: "Ahead and Behind"
        case .repository: "Repository"
        case .worktree: "Worktree"
        case .pullRequest: "Pull Request"
        case .directory: "Directory"
        case .projectDirectory: "Project Directory"
        case .addedDirectories: "Added Directories"
        case .sessionName: "Session Name"
        case .sessionID: "Session ID"
        case .agent: "Agent"
        case .version: "Claude Code Version"
        case .outputStyle: "Output Style"
        case .vimMode: "Vim Mode"
        case .text: "Text"
        }
    }

    /// SF Symbol name.
    var symbol: String {
        switch self {
        case .model: "cpu"
        case .effort: "gauge.with.dots.needle.50percent"
        case .permissionMode: "hand.raised"
        case .thinking: "brain"
        case .fastMode: "bolt"
        case .contextTokens, .contextUsed, .contextRemaining: "chart.pie"
        case .contextWindow: "square.dashed"
        case .inputTokens: "arrow.down.circle"
        case .outputTokens: "arrow.up.circle"
        case .over200k: "exclamationmark.triangle"
        case .cost: "dollarsign.circle"
        case .sessionDuration: "clock"
        case .apiDuration: "network"
        case .linesChanged: "plusminus"
        case .cacheTimer: "timer"
        case .cacheHitRatio: "archivebox"
        case .usage, .fiveHourUsage, .sevenDayUsage: "hourglass"
        case .fiveHourReset, .sevenDayReset: "arrow.clockwise"
        case .spendLimit: "creditcard"
        case .gitBranch: "arrow.triangle.branch"
        case .gitStatus: "pencil"
        case .gitAheadBehind: "arrow.up.arrow.down"
        case .repository: "shippingbox"
        case .worktree: "square.stack"
        case .pullRequest: "arrow.triangle.pull"
        case .directory, .projectDirectory: "folder"
        case .addedDirectories: "folder.badge.plus"
        case .sessionName: "text.bubble"
        case .sessionID: "number"
        case .agent: "person.crop.circle"
        case .version: "info.circle"
        case .outputStyle: "textformat"
        case .vimMode: "keyboard"
        case .text: "character"
        }
    }
}
