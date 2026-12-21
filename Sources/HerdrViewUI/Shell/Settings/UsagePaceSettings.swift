import StatuslineKit
import SwiftUI

/// Section of Settings › General: pacing of the usage meter by working days and hours.
struct UsagePaceSettings: View {
    @AppStorage(PreferenceKey.paceByWorkingHours) private var isEnabled = false
    @AppStorage(PreferenceKey.workingDays) private var days = WorkSchedule.standard.weekdayMask
    @AppStorage(PreferenceKey.workingHoursStart) private var start = WorkSchedule.standard.start
    @AppStorage(PreferenceKey.workingHoursEnd) private var end = WorkSchedule.standard.end

    var body: some View {
        Section {
            Toggle("Pace by working hours", isOn: $isEnabled)
            if isEnabled {
                LabeledContent("Working days") {
                    HStack(spacing: 12) {
                        ForEach(Self.weekdayOrder, id: \.self) { weekday in
                            Toggle(Self.calendar.shortWeekdaySymbols[weekday - 1], isOn: dayBinding(weekday))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
                DatePicker("Start", selection: timeBinding($start), displayedComponents: .hourAndMinute)
                DatePicker("End", selection: timeBinding($end), displayedComponents: .hourAndMinute)
            }
        } header: {
            Text("Usage Limits")
        } footer: {
            Text(footer).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var footer: String {
        guard isEnabled else { return "The pace tick of the usage meter assumes even use over the whole window." }
        var text = "The pace tick of the usage meter assumes even use over the working hours in the window."
        if end <= start { text += " Working hours end the next day." }
        return text
    }

    private static let calendar = Calendar.autoupdatingCurrent

    /// Weekday numbers from the first weekday of the locale.
    private static var weekdayOrder: [Int] { (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 } }

    private func dayBinding(_ weekday: Int) -> Binding<Bool> {
        let bit = 1 << (weekday - 1)
        return Binding { days & bit != 0 } set: { days = $0 ? days | bit : days & ~bit }
    }

    /// Minutes after midnight as a time of day for `DatePicker`.
    private func timeBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        let calendar = Self.calendar
        let midnight = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        return Binding {
            calendar.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: midnight)
                ?? midnight
        } set: { date in
            let components = calendar.dateComponents([.hour, .minute], from: date)
            minutes.wrappedValue = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        }
    }
}
