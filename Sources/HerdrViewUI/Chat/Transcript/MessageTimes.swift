import AgentKit
import Foundation
import SwiftUI

/// Which messages show their time (`PreferenceKey.messageTimes`).
enum MessageTimeStyle: String, CaseIterable, Sendable {
    /// Under the last prompt and the last closing message only.
    case last
    /// Under every prompt and every closing message of a turn.
    case every
    case off

    var title: String {
        switch self {
        case .last: "Last message"
        case .every: "Every message"
        case .off: "None"
        }
    }
}

extension EnvironmentValues {
    /// A moment of the current calendar day, the reference for day names in message times (`MessageTimeDay`).
    @Entry var messageTimeToday = Date()
}

/// Message times of transcript blocks. Pure.
enum MessageTimes {
    static func reserveReplyTime(
        style: MessageTimeStyle, lastBlock: ConversationBlock?, streaming: ConversationItem?, lastItem: ConversationItem?
    ) -> Bool {
        guard style != .off else { return false }
        if let streaming { return streaming.timestamp != nil }
        if case let .reply(items) = lastBlock { return items.last?.timestamp != nil }
        return lastItem?.timestamp != nil
    }

    /// Time per block id: user prompt items take the item timestamp, replies the timestamp of their last item.
    /// `last` keeps only the last prompt and the last reply; `off` yields none.
    static func times(
        in blocks: some BidirectionalCollection<ConversationBlock>, style: MessageTimeStyle,
        pendingPrompt: Bool = false, runningReplyID: String? = nil
    ) -> [String: Date] {
        guard style != .off else { return [:] }
        var prompts: [(String, Date)] = []
        var replies: [(String, Date)] = []
        for block in blocks.reversed() {
            switch block {
            case let .item(item):
                if style == .every || (!pendingPrompt && prompts.isEmpty), case .userPrompt = item.content, let date = item.timestamp {
                    prompts.append((block.id, date))
                }
            case let .reply(items):
                if block.id != runningReplyID, style == .every || replies.isEmpty, let date = items.last?.timestamp {
                    replies.append((block.id, date))
                }
            case .work, .finishedSubagents:
                break
            }
            if style == .last, pendingPrompt || !prompts.isEmpty, !replies.isEmpty { break }
        }
        return Dictionary((replies + prompts).reversed(), uniquingKeysWith: { first, _ in first })
    }

    /// Time of day for today (`14:32`, or `2:32 PM` with a 12-hour clock), the relative day name for yesterday
    /// (`Yesterday 09:10`), the weekday within the last week (`Monday 09:10`), else the date (`12 Nov 09:10`, with the
    /// year for an earlier year). Locale and calendar decide the clock and the day names.
    static func text(_ date: Date, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String {
        var time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        time.capitalizationContext = .standalone
        let clock = date.formatted(time)
        let day = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        switch days {
        case ...0:
            return clock
        case 1:
            let relative = DateFormatter()
            relative.locale = locale
            relative.calendar = calendar
            relative.timeZone = calendar.timeZone
            relative.dateStyle = .medium
            relative.timeStyle = .none
            relative.doesRelativeDateFormatting = true
            relative.formattingContext = .standalone
            // A relative formatter names days against the system clock, not `now`; formatting the day before the
            // system day yields the localized "Yesterday" whatever `now` is.
            let systemYesterday = calendar.date(byAdding: .day, value: -1, to: Date()) ?? date
            return "\(relative.string(from: systemYesterday)) \(clock)"
        case 2 ... 6:
            let weekday = date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
            return "\(weekday) \(clock)"
        default:
            var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.abbreviated)
            if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
            return "\(date.formatted(style)) \(clock)"
        }
    }
}

/// Faint message time.
struct MessageTimeLabel: View {
    let date: Date
    @Environment(\.chatTheme) private var theme
    @Environment(\.messageTimeToday) private var today

    var body: some View {
        Text(MessageTimes.text(date, now: today))
            .font(theme.style.body(scaledBy: Self.scale))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize()
            // The time is metadata of the bubble above; selecting a reply should not pick it up.
            .textSelection(.disabled)
    }
}

extension MessageTimeLabel {
    static let scale = 0.76
    /// Gap between a bubble and the time under it.
    static let spacing: CGFloat = 3
    /// Inset of a time under a bubble from the bubble edge, toward the rounded corner.
    static let inset: CGFloat = 6
}

/// Keeps `messageTimeToday` on the current day: "14:32" turns into "Yesterday 14:32" at midnight without other
/// updates. `NSCalendarDayChanged` fires at each day change, once on wake after the day changed during sleep, and on
/// time zone changes; no timer runs.
struct MessageTimeDay: ViewModifier {
    /// Source of the current moment; the harness passes a moved clock.
    var clock: @MainActor () -> Date = { Date() }
    @State private var today = Date()

    func body(content: Content) -> some View {
        content
            .environment(\.messageTimeToday, today)
            .task {
                today = clock()
                for await _ in NotificationCenter.default.notifications(named: .NSCalendarDayChanged).map({ _ in () }) {
                    today = clock()
                }
            }
    }
}
