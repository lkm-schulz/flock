import AgentKit
import Foundation

/// Rate-limit window of a Claude subscription, as the statusline JSON reports it (`rate_limits.five_hour`,
/// `rate_limits.seven_day`).
public enum UsageWindow: String, Sendable, Hashable, CaseIterable {
    case fiveHour
    case sevenDay

    /// Fixed length of the window; the window starts this long before its reset time.
    public var length: TimeInterval {
        switch self {
        case .fiveHour: 5 * 3600
        case .sevenDay: 7 * 86_400
        }
    }

    /// The window in `status`.
    public func limit(in status: SessionStatus) -> RateLimitWindow? {
        switch self {
        case .fiveHour: status.rateLimit(windowMinutes: RateLimit.fiveHours)
        case .sevenDay: status.rateLimit(windowMinutes: RateLimit.sevenDays)
        }
    }
}

/// Use of one rate-limit window at an instant, against an even spread of the limit over the window or over the working
/// time in it.
///
/// The expected use is the elapsed fraction of the window: a window that started 1 hour ago and resets in 4 hours
/// expects 20%. With a `WorkSchedule`, the fraction counts working time only: a weekly window holding 45 working hours
/// expects 20% after 9 of them, however much night and weekend lies between. All percentages are 0 to 100 except
/// `projected`, which exceeds 100 when the current rate reaches the limit before the reset.
public struct UsagePace: Sendable, Hashable {
    /// Time that the pace spreads the limit over.
    public enum Basis: Sendable, Hashable {
        /// Every second of the window.
        case window
        /// The working time of a `WorkSchedule` within the window.
        case workingHours
        /// A schedule was given, but the window holds no working time; the pace falls back to `window`.
        case windowWithoutWorkingHours
    }

    /// Points above the expected use from which the window counts as ahead of pace and warns.
    public static let aheadMargin: Double = 10
    /// Use from which the window warns, whatever the pace.
    public static let warningLevel: Double = 75
    /// Use from which the window is critical.
    public static let criticalLevel: Double = 90
    /// Elapsed fraction below which no projection is made; extrapolating the first minutes of a window is noise.
    public static let projectionMinimumElapsed: Double = 0.1

    public var window: UsageWindow
    /// Used percentage of the current window, clamped to 0...100; 0 once the reported window reset.
    public var used: Double
    public var resetsAt: Date?
    /// The reset time lies in the past: the reported use belongs to an ended window, and Claude Code reports the new
    /// window with its next response.
    public var hasReset: Bool
    public var basis: Basis = .window
    /// Elapsed fraction of the time of `basis`, 0...1; nil without reset time or after the reset.
    public var elapsed: Double?
    /// Used percentage at the end of the window if the average rate since the window start continues; nil before
    /// `projectionMinimumElapsed` or without `elapsed`.
    public var projected: Double?
    /// When the average rate since the window start reaches 100%; nil unless that happens before the reset.
    public var limitReachedAt: Date?

    /// Pace of `window` in `limit` at `now`, by the working time of `schedule` when given; nil without used percentage.
    public init?(window: UsageWindow, limit: RateLimitWindow?, now: Date, schedule: WorkSchedule? = nil) {
        guard let reported = limit?.usedPercentage else { return nil }
        self.window = window
        resetsAt = limit?.resetsAt
        hasReset = resetsAt.map { $0 <= now } ?? false
        used = hasReset ? 0 : min(max(reported, 0), 100)
        guard let resetsAt, !hasReset else { return }
        let start = resetsAt.addingTimeInterval(-window.length)
        // Time of the basis in the whole window and up to now, in seconds.
        var total = window.length
        var passed = min(max(now.timeIntervalSince(start), 0), total)
        if let schedule {
            let working = schedule.workingTime(in: DateInterval(start: start, end: resetsAt))
            if working > 0 {
                basis = .workingHours
                total = working
                passed = now > start ? schedule.workingTime(in: DateInterval(start: start, end: now)) : 0
            } else {
                basis = .windowWithoutWorkingHours
            }
        }
        let fraction = min(max(passed / total, 0), 1)
        elapsed = fraction
        guard fraction >= Self.projectionMinimumElapsed else { return }
        let projected = used / fraction
        self.projected = projected
        if projected > 100, used < 100 {
            // Basis time the average rate since the window start needs for the rest of the limit.
            let needed = (100 - used) / used * passed
            limitReachedAt = basis == .workingHours
                ? schedule?.date(afterWorking: needed, from: now, until: resetsAt)
                : now.addingTimeInterval(needed)
        }
    }

    /// Pace of each window of `status` with a used percentage, five-hour first.
    public static func all(in status: SessionStatus, now: Date, schedule: WorkSchedule? = nil) -> [UsagePace] {
        UsageWindow.allCases.compactMap { UsagePace(window: $0, limit: $0.limit(in: status), now: now, schedule: schedule) }
    }

    /// Expected used percentage at an even spread over the time of `basis`; nil without `elapsed`.
    public var expected: Double? { elapsed.map { $0 * 100 } }

    /// Used minus expected percentage points; positive is ahead of pace.
    public var delta: Double? { expected.map { used - $0 } }

    /// Critical from `criticalLevel`; warning from `warningLevel` or `aheadMargin` points ahead of pace.
    public var level: StatuslineLevel {
        if used >= Self.criticalLevel { return .critical }
        if used >= Self.warningLevel || (delta ?? 0) >= Self.aheadMargin { return .warning }
        return .normal
    }
}
