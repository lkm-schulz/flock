import AgentKit
import Foundation
@testable import StatuslineKit
import Testing

@Suite struct StatuslineLayoutTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func cacheTimerPrefersReportedExpiryOverIdleTime() {
        var status = SessionStatus()
        status.idleSince = now.addingTimeInterval(-180)
        #expect(StatuslineWidget.cacheTimer.value(in: status, now: now) == "idle 3m")
        status.promptCache = PromptCache(expiresAt: now.addingTimeInterval(45))
        #expect(StatuslineWidget.cacheTimer.value(in: status, now: now) == "45s")
    }

    @Test func decodesAbsentFlagsAndAppendsMissingWidgetsDisabled() throws {
        let json = #"{"items":[{"widget":"git-branch"},{"widget":"text","text":" on ","joined":true,"icon":true}]}"#
        let layout = try JSONDecoder().decode(StatuslineLayout.self, from: Data(json.utf8))
        #expect(layout.separator == .dot)
        #expect(layout.items[0] == StatuslineItem(.gitBranch))
        #expect(layout.items[1] == StatuslineItem(.text, showsIcon: true, joinsPrevious: true, text: " on "))
        #expect(layout.items.count == 2 + StatuslineWidget.catalog.count - 1)
        #expect(layout.items.dropFirst(2).allSatisfy { !$0.isEnabled && $0.widget != .text })
        #expect(Set(layout.items.map(\.widget)) == Set(StatuslineWidget.allCases))
    }

    @Test func roundTripsThroughJSON() throws {
        var layout = StatuslineLayout.default
        layout.separator = .slash
        layout.items.insert(.text(" ("), at: 1)
        let data = try JSONEncoder().encode(layout)
        #expect(try JSONDecoder().decode(StatuslineLayout.self, from: data) == layout)
        #expect(!String(decoding: data, as: UTF8.self).contains(#""text":"""#))
    }

    @Test func unknownWidgetFailsDecodingWithItsName() {
        let json = #"{"items":[{"widget":"weather"}]}"#
        #expect {
            try JSONDecoder().decode(StatuslineLayout.self, from: Data(json.utf8))
        } throws: { error in
            guard case let .dataCorrupted(context) = error as? DecodingError else { return false }
            return context.debugDescription == #"unknown widget "weather""#
        }
    }

    @Test func runsJoinItemsAndDropEmptyGroups() {
        var status = SessionStatus.sample(model: "Opus 5.5 (1M context)", effort: "high")
        status.git = GitStatus(branch: "main", hasUntracked: true)
        let layout = StatuslineLayout(items: [
            StatuslineItem(.model), .text(" ("), StatuslineItem(.effort, joinsPrevious: true), .text(")"),
            StatuslineItem(.cost), .text(" spent"),
            StatuslineItem(.gitBranch, showsIcon: true), .text(" "), StatuslineItem(.gitStatus, joinsPrevious: true),
            StatuslineItem(.contextUsed, isEnabled: false),
            .text("\u{2605}", joinsPrevious: false),
        ], separator: .bar)
        let runs = layout.runs(for: status, now: now)
        #expect(runs.map(\.text) == ["Opus 5.5 (high)", "main ?", "\u{2605}"])
        #expect(runs[0].items.map(\.widget) == [.model, .text, .effort, .text])
        #expect(layout.text(for: status, now: now) == "Opus 5.5 (high) | main ? | \u{2605}")
        var spaced = layout
        spaced.separator = .space
        #expect(spaced.text(for: status, now: now) == "Opus 5.5 (high)  main ?  \u{2605}")
    }

    @Test func controlWidgetsShowPlaceholderWithoutValue() {
        let layout = StatuslineLayout(items: [StatuslineItem(.model), StatuslineItem(.permissionMode), StatuslineItem(.cost)])
        let status = SessionStatus(settings: [AgentSetting(id: .model, label: "Model"), AgentSetting(id: .mode, label: "Mode")])
        #expect(layout.runs(for: status, now: now).map(\.text) == ["Model", "Mode"])
    }

    @Test func controlWidgetsOfMissingSettingsDropOut() {
        let layout = StatuslineLayout(items: [StatuslineItem(.model), StatuslineItem(.permissionMode), StatuslineItem(.cost)])
        #expect(layout.runs(for: SessionStatus(), now: now).isEmpty)
        // A setting without value or options to choose from (Codex effort of a model the catalog lacks) has nothing to show.
        let fixed = SessionStatus(settings: [AgentSetting(id: .effort, label: "Effort", isEditable: false)])
        #expect(StatuslineLayout(items: [StatuslineItem(.effort)]).runs(for: fixed, now: now).isEmpty)
    }
}

@Suite struct StatuslineWidgetTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private var status: SessionStatus {
        var status = SessionStatus.sample(
            model: "claude-opus-5-5", effort: "low",
            mode: SettingOption(id: "bypassPermissions", label: "Bypass Permissions", style: .unrestricted, shortLabel: "Bypass"),
            fiveHour: RateLimitWindow(usedPercentage: 91, resetsAt: now.addingTimeInterval(10_920)),
            sevenDay: RateLimitWindow(usedPercentage: 46, resetsAt: now.addingTimeInterval(45))
        )
        status.sessionID = "4f2c9e1a-7b3d"
        status.contextUsedPercentage = 72.4
        status.contextWindowSize = 1_000_000
        status.inputTokens = 148_200
        status.outputTokens = 714
        status.costUSD = 0.171
        status.durationMilliseconds = 8_100_000
        status.apiDurationMilliseconds = 5_460_000
        status.linesAdded = 605
        status.linesRemoved = 15
        status.currentDirectory = "/Users/me/app"
        status.git = GitStatus(branch: "main", ahead: 2, behind: 1, hasStaged: true, hasConflicts: true)
        status.contextTokens = 18_600
        status.promptCache = PromptCache(expiresAt: now.addingTimeInterval(-1), hitRatio: 0.981)
        status.thinkingEnabled = false
        status.fastMode = false
        status.version = "2.4.1"
        status.spendLimit = SpendLimit(usedPercentage: 30)
        status.addedDirectories = ["/a", "/b"]
        status.repository = RepositoryIdentity(name: "app")
        status.pullRequest = PullRequestInfo(number: 12, reviewState: "changes_requested", isMergeRequest: true)
        return status
    }

    @Test func formatsValues() {
        let expected: [StatuslineWidget: String?] = [
            .model: "claude-opus-5-5", .effort: "low", .permissionMode: "Bypass", .thinking: "no thinking",
            .fastMode: nil, .contextTokens: "18.6k", .contextUsed: "72%", .contextRemaining: "28% left",
            .contextWindow: "1M", .inputTokens: "in 148.2k", .outputTokens: "out 714", .over200k: nil, .cost: "$0.17",
            .sessionDuration: "2h 15m", .apiDuration: "API 1h 31m", .linesChanged: "+605 \u{2212}15", .cacheTimer: "cold",
            .cacheHitRatio: "98% cached", .fiveHourUsage: "5h 91%", .fiveHourReset: "5h resets 3h 2m",
            .sevenDayUsage: "7d 46%", .usage: "5h 91%, 7d 46%", .sevenDayReset: "7d resets 45s", .spendLimit: "spend 30%", .gitBranch: "main",
            .gitStatus: "!+", .gitAheadBehind: "\u{2191}2 \u{2193}1", .repository: "app", .worktree: nil,
            .pullRequest: "!12 changes requested", .directory: "app", .projectDirectory: nil, .addedDirectories: "+2 dirs",
            .sessionName: nil, .sessionID: "4f2c9e1a", .agent: nil, .version: "v2.4.1", .text: nil,
        ]
        for (widget, value) in expected {
            #expect(widget.value(in: status, now: now) == value, "\(widget)")
        }
    }

    @Test func levelsRiseWithUsage() {
        #expect(StatuslineWidget.contextUsed.level(in: status, now: now) == .warning)
        #expect(StatuslineWidget.fiveHourUsage.level(in: status, now: now) == .critical)
        #expect(StatuslineWidget.sevenDayUsage.level(in: status, now: now) == .normal)
        #expect(StatuslineWidget.cacheTimer.level(in: status, now: now) == .warning)
        #expect(StatuslineWidget.gitStatus.level(in: status, now: now) == .warning)
        #expect(StatuslineWidget.cost.level(in: status, now: now) == .normal)
    }

    @Test func numberFormats() {
        #expect(StatuslineFormat.tokens(950) == "950")
        #expect(StatuslineFormat.tokens(18_000) == "18k")
        #expect(StatuslineFormat.tokens(999_990) == "1M")
        #expect(StatuslineFormat.tokens(1_240_000) == "1.2M")
        #expect(StatuslineFormat.duration(30_000) == "<1m")
        #expect(StatuslineFormat.duration(7_200_000) == "2h")
        #expect(StatuslineFormat.duration(273_600_000) == "3d 4h")
        #expect(StatuslineFormat.countdown(0) == "cold")
        #expect(StatuslineFormat.countdown(59.9) == "59s")
        #expect(StatuslineFormat.countdown(300) == "5m")
    }

    /// The text holds until the change instant and differs right at it in the seconds and minutes ranges; in the days
    /// range only the hour shows, so a minute boundary changes nothing.
    @Test func countdownChangeIsNextTextChange() throws {
        let F = StatuslineFormat.self
        for remaining in [0.4, 1, 45.3, 59.99, 60, 60.5, 119, 3_599.2, 7_260, 90_061] {
            let deadline = now.addingTimeInterval(remaining)
            let change = try #require(F.nextCountdownChange(to: deadline, after: now))
            let text = F.countdown(remaining)
            if remaining < 86_400 { #expect(F.countdown(deadline.timeIntervalSince(change)) != text, "remaining \(remaining)") }
            let before = change.addingTimeInterval(-0.1)
            if before > now { #expect(F.countdown(deadline.timeIntervalSince(before)) == text, "remaining \(remaining)") }
        }
        #expect(F.nextCountdownChange(to: now, after: now) == nil)
        #expect(F.nextCountdownChange(to: now.addingTimeInterval(-5), after: now) == nil)
    }

    @Test func layoutCountdownChangeIsEarliestEnabledCountdown() throws {
        var status = SessionStatus.sample(fiveHour: RateLimitWindow(resetsAt: now.addingTimeInterval(30.2)))
        status.promptCache = PromptCache(expiresAt: now.addingTimeInterval(300.5))
        func offset(_ layout: StatuslineLayout, after: TimeInterval = 0) throws -> TimeInterval {
            try #require(layout.nextCountdownChange(for: status, after: now.addingTimeInterval(after))).timeIntervalSince(now)
        }
        let cacheOnly = StatuslineLayout(items: [StatuslineItem(.model), StatuslineItem(.cacheTimer)])
        #expect(abs(try offset(cacheOnly) - 0.55) < 1e-6)
        var both = StatuslineLayout(items: [StatuslineItem(.cacheTimer), StatuslineItem(.fiveHourReset)])
        #expect(abs(try offset(both) - 0.25) < 1e-6)
        both.items[1].isEnabled = false
        #expect(abs(try offset(both, after: 1) - 60.55) < 1e-6)
        #expect(StatuslineLayout.default.nextCountdownChange(for: SessionStatus(), after: now) == nil)
    }
}

@Suite struct CCStatuslineImportTests {
    /// `lines` of a ccstatusline settings file (format version 4).
    static let settings = #"""
    {"version":4,"lines":[[
     {"id":"1","type":"model","rawValue":true},{"id":"2","type":"custom-text","customText":" ("},
     {"id":"3","type":"thinking-effort","rawValue":true},{"id":"4","type":"custom-symbol","customSymbol":")"},
     {"id":"5","type":"separator","character":"•"},{"id":"6","type":"context-length"},
     {"id":"7","type":"separator"},{"id":"8","type":"git-branch"},{"id":"9","type":"custom-symbol","customSymbol":" "},
     {"id":"10","type":"git-status"},{"id":"11","type":"flex-separator"},{"id":"12","type":"custom-command"},
     {"id":"13","type":"session-clock"},{"id":"14","type":"powerline-x"},{"id":"15","type":"custom-command"}
    ],[{"id":"16","type":"session-cost"}]]}
    """#

    @Test func convertsFirstLineIntoRuns() throws {
        let result = try CCStatuslineImport(settings: Data(Self.settings.utf8), path: "/s.json")
        #expect(result.skippedTypes == ["custom-command", "powerline-x"])
        #expect(result.layout.separator == .dot)
        let enabled = result.layout.items.filter(\.isEnabled)
        #expect(enabled == [
            StatuslineItem(.model), .text(" ("), StatuslineItem(.effort, joinsPrevious: true), .text(")"),
            StatuslineItem(.contextTokens),
            StatuslineItem(.gitBranch), .text(" "), StatuslineItem(.gitStatus, joinsPrevious: true),
            StatuslineItem(.sessionDuration),
        ])
        #expect(result.layout.items.count == enabled.count - 6 + StatuslineWidget.catalog.count)
        var status = SessionStatus.sample(model: "Opus 5.5", effort: "high")
        status.git = GitStatus(branch: "main")
        #expect(result.layout.text(for: status) == "Opus 5.5 (high) \u{00B7} main")
    }

    @Test func separatorCharacterPicksStyle() throws {
        func style(_ widgets: String) throws -> StatuslineSeparator {
            try CCStatuslineImport(settings: Data(#"{"lines":[[\#(widgets)]]}"#.utf8)).layout.separator
        }
        #expect(try style(#"{"type":"model"}"#) == .bar)
        #expect(try style(#"{"type":"separator"}"#) == .bar)
        #expect(try style(#"{"type":"separator","character":" "}"#) == .space)
        #expect(try style(#"{"type":"separator","character":" / "}"#) == .slash)
        #expect(try style(#"{"type":"flex-separator"},{"type":"separator","character":"·"}"#) == .dot)
    }

    @Test func rejectsMalformedSettings() {
        #expect(throws: StatuslineError.invalidImport(path: "/s.json", reason: #"no "lines" array"#)) {
            try CCStatuslineImport(settings: Data(#"{"version":4}"#.utf8), path: "/s.json")
        }
        #expect {
            try CCStatuslineImport.read(from: URL(filePath: "/nonexistent/settings.json"))
        } throws: { error in
            if case .io(path: "/nonexistent/settings.json", _) = error as? StatuslineError { true } else { false }
        }
    }
}

@Suite struct UsagePaceTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func pace(_ window: UsageWindow = .fiveHour, used: Double?, resetsIn: TimeInterval?) -> UsagePace? {
        UsagePace(
            window: window,
            limit: RateLimitWindow(usedPercentage: used, resetsAt: resetsIn.map { now.addingTimeInterval($0) }), now: now
        )
    }

    @Test func expectedUseIsElapsedFractionOfWindow() throws {
        // Five-hour window resetting in 4 h started 1 h ago: 20% expected.
        let fiveHour = try #require(pace(used: 35, resetsIn: 4 * 3600))
        #expect(fiveHour.elapsed == 0.2)
        #expect(fiveHour.expected == 20)
        #expect(fiveHour.delta == 15)
        #expect(fiveHour.level == .warning)
        let sevenDay = try #require(pace(.sevenDay, used: 40, resetsIn: 3.5 * 86_400))
        #expect(sevenDay.expected == 50)
        #expect(sevenDay.delta == -10)
        #expect(sevenDay.level == .normal)
    }

    @Test func projectsAverageRateToResetAndLimit() throws {
        let under = try #require(pace(used: 30, resetsIn: 2.5 * 3600))
        #expect(under.projected == 60)
        #expect(under.limitReachedAt == nil)
        // 50% in 2 h: 25% per hour reaches 100% in 2 more hours, before the reset in 3 h.
        let over = try #require(pace(used: 50, resetsIn: 3 * 3600))
        #expect(abs(try #require(over.projected) - 125) < 1e-9)
        #expect(over.limitReachedAt == now.addingTimeInterval(2 * 3600))
        #expect(over.level == .warning)
    }

    @Test func noProjectionEarlyInWindow() throws {
        let early = try #require(pace(used: 4, resetsIn: 4.75 * 3600))
        #expect(early.expected == 5)
        #expect(early.projected == nil)
        #expect(early.limitReachedAt == nil)
    }

    @Test func clampsUseAndElapsedFraction() throws {
        let over = try #require(pace(used: 140, resetsIn: 3600))
        #expect(over.used == 100)
        #expect(over.level == .critical)
        #expect(over.limitReachedAt == nil)
        // Reset farther away than the window length: the window has not started.
        let future = try #require(pace(used: 10, resetsIn: 6 * 3600))
        #expect(future.elapsed == 0)
        #expect(try #require(pace(used: -5, resetsIn: 3600)).used == 0)
    }

    @Test func missingDataLeavesPaceOpen() throws {
        #expect(pace(used: nil, resetsIn: 3600) == nil)
        #expect(UsagePace(window: .fiveHour, limit: nil, now: now) == nil)
        let noReset = try #require(pace(used: 80, resetsIn: nil))
        #expect(noReset.elapsed == nil)
        #expect(noReset.delta == nil)
        #expect(noReset.projected == nil)
        #expect(noReset.level == .warning)
    }

    @Test func endedWindowCountsAsReset() throws {
        let ended = try #require(pace(used: 95, resetsIn: -60))
        #expect(ended.hasReset)
        #expect(ended.used == 0)
        #expect(ended.elapsed == nil)
        #expect(ended.level == .normal)
    }

    @Test func usageWidgetCombinesWindows() {
        let status = SessionStatus.sample(
            fiveHour: RateLimitWindow(usedPercentage: 92, resetsAt: now.addingTimeInterval(3600)),
            sevenDay: RateLimitWindow(usedPercentage: 18, resetsAt: now.addingTimeInterval(86_400))
        )
        #expect(StatuslineWidget.usage.value(in: status, now: now) == "5h 92%, 7d 18%")
        #expect(StatuslineWidget.usage.level(in: status, now: now) == .critical)
        #expect(StatuslineWidget.usage.value(in: SessionStatus(), now: now) == nil)
        #expect(StatuslineWidget.usage.level(in: SessionStatus(), now: now) == .normal)
    }
}

@Suite struct WorkScheduleTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    /// Wall-clock time in Berlin.
    private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, year: Int = 2026) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func schedule(_ weekdays: Set<Int> = [2, 3, 4, 5, 6], _ start: Int = 9, _ end: Int = 18) -> WorkSchedule {
        WorkSchedule(weekdays: weekdays, start: start * 60, end: end * 60, calendar: Self.calendar)
    }

    private func hours(_ schedule: WorkSchedule, _ from: Date, _ to: Date) -> Double {
        schedule.workingTime(in: DateInterval(start: from, end: to)) / 3600
    }

    @Test func countsWorkingDaysAcrossWeekBoundary() {
        // Fri 2026-11-20 12:00 to Mon 11-23 12:00: Friday afternoon and Monday morning, no weekend.
        #expect(hours(schedule(), date(11, 20, 12), date(11, 23, 12)) == 9)
        #expect(hours(schedule(), date(11, 21, 0), date(11, 23, 0)) == 0)
        #expect(hours(schedule(), date(11, 16, 0), date(11, 23, 0)) == 45)
        #expect(hours(schedule([]), date(11, 16, 0), date(11, 23, 0)) == 0)
    }

    @Test func clipsShiftsAtIntervalEnds() {
        #expect(hours(schedule(), date(11, 17, 15), date(11, 17, 20)) == 3)
        #expect(hours(schedule(), date(11, 17, 10, 30), date(11, 17, 11)) == 0.5)
        #expect(hours(schedule(), date(11, 17, 19), date(11, 17, 23)) == 0)
    }

    @Test func overnightShiftBelongsToItsStartDay() {
        // 22:00 to 06:00 on weekdays: the Friday shift runs into Saturday, none starts on Saturday.
        let night = schedule([2, 3, 4, 5, 6], 22, 6)
        #expect(hours(night, date(11, 21, 0), date(11, 22, 12)) == 6)
        #expect(hours(night, date(11, 17, 12), date(11, 18, 12)) == 8)
        // Equal start and end: whole days.
        #expect(hours(schedule(Set(1...7), 0, 0), date(11, 17, 5), date(11, 19, 5)) == 48)
    }

    @Test func followsWallClockAcrossDaylightSavingChanges() {
        let everyDay = schedule(Set(1...7))
        // Sun 2026-03-29, clocks go from 02:00 to 03:00: the shift still starts at 09:00 local time.
        #expect(hours(everyDay, date(3, 29, 0), date(3, 29, 12)) == 3)
        #expect(hours(everyDay, date(3, 23, 0), date(3, 30, 0)) == 63)
        // A night shift spanning the change is an hour shorter in spring and an hour longer in autumn.
        let night = schedule(Set(1...7), 22, 6)
        #expect(hours(night, date(3, 28, 20), date(3, 29, 12)) == 7)
        #expect(hours(night, date(10, 24, 20), date(10, 25, 12)) == 9)
    }

    @Test func convertsWorkingTimeBackToWallTime() {
        let schedule = schedule()
        // 12 working hours from Tuesday evening: all of Wednesday, then 3 hours of Thursday.
        #expect(schedule.date(afterWorking: 12 * 3600, from: date(11, 17, 20), until: date(11, 23, 9)) == date(11, 19, 12))
        #expect(schedule.date(afterWorking: 3600, from: date(11, 17, 10), until: date(11, 23, 9)) == date(11, 17, 11))
        #expect(schedule.date(afterWorking: 0, from: date(11, 21, 10), until: date(11, 23, 9)) == date(11, 21, 10))
        // Not reached before the limit.
        #expect(schedule.date(afterWorking: 50 * 3600, from: date(11, 16, 9), until: date(11, 23, 9)) == nil)
    }
}

@Suite struct WorkingHoursPaceTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    private let schedule = WorkSchedule(weekdays: [2, 3, 4, 5, 6], start: 9 * 60, end: 18 * 60, calendar: calendar)

    private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    private func pace(_ window: UsageWindow, used: Double, resetsAt: Date, now: Date) -> UsagePace? {
        UsagePace(window: window, limit: RateLimitWindow(usedPercentage: used, resetsAt: resetsAt), now: now, schedule: schedule)
    }

    @Test func weeklyExpectationCountsWorkingTimeOnly() throws {
        // Window Mon 11-16 09:00 to Mon 11-23 09:00 holds 45 working hours; by Wed 13:30, 22.5 of them passed.
        let midweek = try #require(pace(.sevenDay, used: 40, resetsAt: date(11, 23, 9), now: date(11, 18, 13, 30)))
        #expect(midweek.basis == .workingHours)
        #expect(midweek.expected == 50)
        #expect(midweek.delta == -10)
        // Saturday: every working hour of the window has passed.
        let weekend = try #require(pace(.sevenDay, used: 70, resetsAt: date(11, 23, 9), now: date(11, 21, 12)))
        #expect(weekend.expected == 100)
        #expect(weekend.level == .normal)
    }

    @Test func fiveHourWindowStartingMidShift() throws {
        // Window 15:00 to 20:00 holds the 3 working hours to 18:00.
        let inShift = try #require(pace(.fiveHour, used: 30, resetsAt: date(11, 17, 20), now: date(11, 17, 16)))
        #expect(abs(try #require(inShift.expected) - 100.0 / 3) < 1e-9)
        let afterShift = try #require(pace(.fiveHour, used: 30, resetsAt: date(11, 17, 20), now: date(11, 17, 19)))
        #expect(afterShift.expected == 100)
        // Window 06:00 to 11:00 before the shift starts: nothing expected yet, no projection.
        let early = try #require(pace(.fiveHour, used: 5, resetsAt: date(11, 17, 11), now: date(11, 17, 8)))
        #expect(early.expected == 0)
        #expect(early.delta == 5)
        #expect(early.projected == nil)
    }

    @Test func windowWithoutWorkingTimeFallsBackToWindowPace() throws {
        // Tuesday night 22:00 to 03:00: no working hours, so the even spread over the window applies.
        let night = try #require(pace(.fiveHour, used: 20, resetsAt: date(11, 18, 3), now: date(11, 17, 23)))
        #expect(night.basis == .windowWithoutWorkingHours)
        #expect(night.expected == 20)
        let unscheduled = try #require(UsagePace(
            window: .fiveHour, limit: RateLimitWindow(usedPercentage: 20, resetsAt: date(11, 18, 3)), now: date(11, 17, 23)
        ))
        #expect(unscheduled.basis == .window)
        #expect(unscheduled.expected == night.expected)
    }

    @Test func projectionAndLimitUseWorkingTime() throws {
        // 60% after 18 of 45 working hours (Tue 18:00): 150% by reset; the remaining 40% take 12 more working hours,
        // which end Thursday 12:00, also when asked Tuesday evening.
        for now in [date(11, 17, 18), date(11, 17, 20)] {
            let ahead = try #require(pace(.sevenDay, used: 60, resetsAt: date(11, 23, 9), now: now))
            #expect(abs(try #require(ahead.projected) - 150) < 1e-9)
            let reached = try #require(ahead.limitReachedAt)
            #expect(abs(reached.timeIntervalSince(date(11, 19, 12))) < 1e-3)
        }
        let under = try #require(pace(.sevenDay, used: 30, resetsAt: date(11, 23, 9), now: date(11, 17, 18)))
        #expect(abs(try #require(under.projected) - 75) < 1e-9)
        #expect(under.limitReachedAt == nil)
    }
}

@Suite struct StatuslineMigrationTests {
    private func decode(_ layout: StatuslineLayout) throws -> StatuslineLayout {
        // Encodes the raw items, as a file written before the `usage` widget lists them, without normalizing.
        try JSONDecoder().decode(StatuslineLayout.self, from: JSONEncoder().encode(layout))
    }

    @Test func legacyDefaultBecomesCurrentDefault() throws {
        let legacy = StatuslineLayout(
            items: StatuslineLayout.legacyDefaultItems
                + StatuslineWidget.catalog.filter { $0 != .usage && $0 != .fiveHourUsage && $0 != .sevenDayUsage }
                .map { StatuslineItem($0, isEnabled: false) },
            separator: .bar
        )
        var expected = StatuslineLayout.default
        expected.separator = .bar
        #expect(try decode(legacy) == expected)
    }

    @Test func customizedLayoutKeepsItsItems() throws {
        var custom = StatuslineLayout(items: StatuslineLayout.legacyDefaultItems)
        custom.items.removeFirst()
        let decoded = try decode(custom)
        #expect(Array(decoded.items.prefix(custom.items.count)) == custom.items)
        #expect(decoded.items.contains(StatuslineItem(.usage, isEnabled: false)))
        var withText = StatuslineLayout(items: StatuslineLayout.legacyDefaultItems + [StatuslineItem.text("x", joinsPrevious: false)])
        withText.items[withText.items.count - 1].isEnabled = false
        #expect(try decode(withText).items.contains { $0.widget == .text })
        #expect(try decode(withText).items.contains(StatuslineItem(.fiveHourUsage)))
    }
}

extension SessionStatus {
    /// Status with the model shown as `model`, the effort as `effort` and the mode as `mode`, as an adapter reports
    /// them: each setting offers only its current value.
    static func sample(
        model: String? = nil, effort: String? = nil, mode: SettingOption? = nil, fiveHour: RateLimitWindow? = nil,
        sevenDay: RateLimitWindow? = nil
    ) -> SessionStatus {
        var settings: [AgentSetting] = []
        if let model { settings.append(AgentSetting(id: .model, label: "Model", current: model)) }
        if let effort {
            settings.append(AgentSetting(
                id: .effort, label: "Effort", options: [SettingOption(id: effort, label: effort.capitalized, shortLabel: effort)],
                current: effort
            ))
        }
        if let mode { settings.append(AgentSetting(id: .mode, label: "Mode", options: [mode], current: mode.id)) }
        return SessionStatus(
            settings: settings,
            rateLimits: [
                fiveHour.map { RateLimit(windowMinutes: RateLimit.fiveHours, usage: $0) },
                sevenDay.map { RateLimit(windowMinutes: RateLimit.sevenDays, usage: $0) },
            ].compactMap(\.self)
        )
    }
}
