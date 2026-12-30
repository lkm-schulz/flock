import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import StatuslineKit
import SwiftUI

/// Screenshots of the usage meter: the status bar of the default layout in each usage state for both meter styles,
/// `ChatView` with the meter at laptop and large-display size, and the usage card of each state; light and dark.
/// Prints the status bar height with the meter and with the numeric usage items, which must match.
@MainActor
enum UsageShots {
    static let now = Date()

    /// Usage states: under pace, ahead of pace, critical, no reset time, window already reset.
    static let states: [(name: String, status: StatusSnapshot)] = [
        ("under", status(five: (22, 3 * 3600), seven: (30, 3.2 * 86_400))),
        ("ahead", status(five: (48, 3.75 * 3600), seven: (52, 4.2 * 86_400))),
        ("critical", status(five: (93, 1 * 3600), seven: (78, 2 * 86_400))),
        ("no-reset", status(five: (41, nil), seven: (18, nil))),
        ("reset", status(five: (64, -600), seven: (35, 5 * 86_400))),
    ]

    static func status(five: (Double, TimeInterval?), seven: (Double, TimeInterval?)) -> StatusSnapshot {
        var status = SampleChat.status
        status.fiveHourLimit = RateLimitWindow(usedPercentage: five.0, resetsAt: five.1.map { now.addingTimeInterval($0) })
        status.sevenDayLimit = RateLimitWindow(usedPercentage: seven.0, resetsAt: seven.1.map { now.addingTimeInterval($0) })
        return status
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        printHeights()
        for style in UsageMeterStyle.allCases {
            for dark in [false, true] {
                let url = directory.appending(path: "usage-statusline-\(style.rawValue)-\(dark ? "dark" : "light").png")
                Snapshot.write(strip.environment(\.usageMeterStyle, style), size: CGSize(width: 960, height: 300), dark: dark, to: url)
                print(url.path)
            }
        }
        for (sizeName, size) in Shots.sizes {
            for dark in [false, true] {
                let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, status: states[1].status)
                services.start()
                let url = directory.appending(path: "usage-chat-\(sizeName)-\(dark ? "dark" : "light").png")
                Snapshot.write(
                    ChatView(pane: SampleChat.pane).environment(services), size: size, dark: dark, to: url,
                    settle: .milliseconds(1500)
                )
                print(url.path)
            }
        }
        for dark in [false, true] {
            let url = directory.appending(path: "usage-card-\(dark ? "dark" : "light").png")
            Snapshot.write(cards, size: CGSize(width: 5 * 312 + 16, height: 380), dark: dark, to: url)
            print(url.path)
        }
        workingHours(directory: directory)
    }

    /// Mon–Fri 9:00–18:00 in the local time zone.
    static let schedule = WorkSchedule(weekdays: [2, 3, 4, 5, 6], start: 9 * 60, end: 18 * 60)

    /// Clock times of the working-hours shots, in the week of a weekly window from Mon 2026-11-16 09:00 to Mon 11-23
    /// 09:00: before, during and after a shift, and on the weekend.
    static let clockTimes: [(name: String, date: Date)] = [
        ("Tue 08:00", local(17, 8)), ("Tue 11:30", local(17, 11, 30)), ("Wed 16:00", local(18, 16)),
        ("Wed 21:00", local(18, 21)), ("Sat 12:00", local(21, 12)),
    ]

    private static func local(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    /// Usage at `now`: 30% of a five-hour window that started 2 hours ago, 45% of the weekly window.
    private static func workingStatus(at now: Date) -> StatusSnapshot {
        var status = SampleChat.status
        status.fiveHourLimit = RateLimitWindow(usedPercentage: 30, resetsAt: now.addingTimeInterval(3 * 3600))
        status.sevenDayLimit = RateLimitWindow(usedPercentage: 45, resetsAt: local(23, 9))
        return status
    }

    /// Usage cards at each clock time, paced over the whole window and by working hours; status bar with the
    /// preference on; Settings › General with the working-hours section; light and dark. Prints each expected use.
    private static func workingHours(directory: URL) {
        for (name, date) in clockTimes {
            let even = UsagePace.all(in: workingStatus(at: date).session, now: date)
            let working = UsagePace.all(in: workingStatus(at: date).session, now: date, schedule: schedule)
            let describe = { (paces: [UsagePace]) in
                paces.map { "\($0.window) \($0.expected.map { String(format: "%.0f", $0) } ?? "-")% \($0.basis)" }
                    .joined(separator: ", ")
            }
            print("\(name): even \(describe(even)); working \(describe(working))")
        }
        for dark in [false, true] {
            let url = directory.appending(path: "usage-workhours-cards-\(dark ? "dark" : "light").png")
            Snapshot.write(workingCards, size: CGSize(width: 2 * 312 + 140, height: 5 * 330 + 60), dark: dark, to: url)
            print(url.path)
        }
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: PreferenceKey.paceByWorkingHours)
        for dark in [false, true] {
            let url = directory.appending(path: "usage-workhours-statusline-\(dark ? "dark" : "light").png")
            Snapshot.write(strip, size: CGSize(width: 960, height: 300), dark: dark, to: url)
            print(url.path)
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            let settingsURL = directory.appending(path: "settings-general-workhours-\(dark ? "dark" : "light").png")
            Snapshot.write(GeneralSettings().environment(services), size: CGSize(width: 640, height: 1000), dark: dark, to: settingsURL)
            print(settingsURL.path)
        }
        defaults.removeObject(forKey: PreferenceKey.paceByWorkingHours)
    }

    private static var workingCards: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 16) {
            GridRow {
                Color.clear.frame(width: 80, height: 1)
                Text("Whole window").font(.caption).foregroundStyle(.tertiary)
                Text("Mon–Fri 9:00–18:00").font(.caption).foregroundStyle(.tertiary)
            }
            ForEach(clockTimes, id: \.name) { time in
                GridRow {
                    Text(time.name).font(.caption).foregroundStyle(.tertiary)
                    ForEach([nil, schedule], id: \.self) { schedule in
                        UsageCard(paces: UsagePace.all(in: workingStatus(at: time.date).session, now: time.date, schedule: schedule), now: time.date)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .shadow(radius: 6, y: 2)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }

    private static var strip: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 18) {
            ForEach(states, id: \.name) { state in
                GridRow {
                    Text(state.name).font(.caption).foregroundStyle(.tertiary)
                    StatusBar(status: state.status.session, layout: .default)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }

    /// Cards on a popover-like rounded material, as the status item presents them.
    private static var cards: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(states, id: \.name) { state in
                VStack(alignment: .leading, spacing: 6) {
                    Text(state.name).font(.caption).foregroundStyle(.tertiary)
                    UsageCard(paces: UsagePace.all(in: state.status.session, now: now), now: now)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .shadow(radius: 6, y: 2)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }

    /// Fitting height of the status bar with the meter and with the numeric items it replaces.
    private static func printHeights() {
        var legacy = StatuslineLayout.default
        if let index = legacy.items.firstIndex(where: { $0.widget == .usage }) {
            legacy.items[index].isEnabled = false
            legacy.items.insert(StatuslineItem(.fiveHourUsage), at: index)
            legacy.items.insert(StatuslineItem(.sevenDayUsage), at: index + 1)
        }
        for style in UsageMeterStyle.allCases {
            let meter = NSHostingView(rootView: StatusBar(status: states[1].status.session, layout: .default).environment(\.usageMeterStyle, style))
            let numbers = NSHostingView(rootView: StatusBar(status: states[1].status.session, layout: legacy))
            print("status bar height \(style.rawValue): \(meter.fittingSize.height), numbers: \(numbers.fittingSize.height)")
        }
    }
}
