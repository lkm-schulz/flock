import Foundation

/// Working days and daily working hours, read as wall-clock times in the time zone of `calendar`.
///
/// Each working day holds one shift from `start` to `end`. An `end` at or before `start` ends on the next day, so a
/// shift belongs to the day it starts on; `start == end` is a full day. Shift bounds are computed per day from the
/// calendar, so a daylight saving change shortens or lengthens only a shift that spans it.
public struct WorkSchedule: Sendable, Hashable {
    /// Working days as `Calendar` weekday numbers, 1 (Sunday) to 7 (Saturday).
    public var weekdays: Set<Int>
    /// Start of a shift in minutes after midnight, 0..<1440.
    public var start: Int
    /// End of a shift in minutes after midnight, 0...1440.
    public var end: Int
    /// Calendar whose time zone places the shifts; `autoupdatingCurrent` follows time zone changes of the system.
    public var calendar: Calendar

    public init(weekdays: Set<Int>, start: Int, end: Int, calendar: Calendar = .autoupdatingCurrent) {
        self.weekdays = weekdays
        self.start = min(max(start, 0), 1439)
        self.end = min(max(end, 0), 1440)
        self.calendar = calendar
    }

    /// Sunday to Friday, 9:00 to 21:00.
    public static let standard = WorkSchedule(weekdays: [1, 2, 3, 4, 5, 6], start: 9 * 60, end: 21 * 60)

    /// Shifts overlapping `interval`, clipped to it, in time order; shifts of zero length are left out.
    public func shifts(in interval: DateInterval) -> [DateInterval] {
        // A shift of the previous day can end inside the interval.
        guard var day = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: interval.start)) else { return [] }
        var shifts: [DateInterval] = []
        while day < interval.end {
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            if weekdays.contains(calendar.component(.weekday, from: day)),
               let shiftStart = time(start, on: day),
               let shiftEnd = end > start ? time(end, on: day) : time(end, on: next)
            {
                let clippedStart = max(shiftStart, interval.start)
                let clippedEnd = min(shiftEnd, interval.end)
                if clippedEnd > clippedStart { shifts.append(DateInterval(start: clippedStart, end: clippedEnd)) }
            }
            day = next
        }
        return shifts
    }

    /// Working time within `interval` in seconds.
    public func workingTime(in interval: DateInterval) -> TimeInterval {
        shifts(in: interval).reduce(0) { $0 + $1.duration }
    }

    /// Instant at which `duration` seconds of working time have passed after `date`; nil when that is after `limit`.
    public func date(afterWorking duration: TimeInterval, from date: Date, until limit: Date) -> Date? {
        guard duration > 0 else { return date }
        guard limit > date else { return nil }
        var remaining = duration
        for shift in shifts(in: DateInterval(start: date, end: limit)) {
            if remaining <= shift.duration { return shift.start.addingTimeInterval(remaining) }
            remaining -= shift.duration
        }
        return nil
    }

    /// `minutes` after midnight on the day starting at `day`, as a wall-clock time; 1440 is the start of the next day.
    /// A time inside a daylight saving gap resolves to the instant the calendar gives for it, at or after the gap.
    private func time(_ minutes: Int, on day: Date) -> Date? {
        if minutes >= 1440 { return calendar.date(byAdding: .day, value: 1, to: day) }
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = minutes / 60
        components.minute = minutes % 60
        return calendar.date(from: components)
    }
}
