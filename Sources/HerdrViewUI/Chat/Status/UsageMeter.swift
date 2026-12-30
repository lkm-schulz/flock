import StatuslineKit
import SwiftUI

/// Drawing of the usage meter in the status bar.
enum UsageMeterStyle: String, CaseIterable {
    /// Two thin stacked bars, five-hour on top.
    case bars
    /// Two small rings side by side, five-hour first.
    case rings

    static let `default`: UsageMeterStyle = .bars
}

extension EnvironmentValues {
    @Entry var usageMeterStyle: UsageMeterStyle = .default
}

extension StatuslineLevel {
    /// Foreground of a value at this level: secondary, orange, red. Hierarchical, so it resolves against the
    /// foreground style around it.
    var style: AnyShapeStyle {
        switch self {
        case .normal: AnyShapeStyle(.secondary)
        case .warning: AnyShapeStyle(.orange)
        case .critical: AnyShapeStyle(.red)
        }
    }

    /// Fill of a meter at this level; fixed colors, so a meter inside a colored status item keeps its contrast.
    var meterColor: Color {
        switch self {
        case .normal: Color.secondary
        case .warning: Color.orange
        case .critical: Color.red
        }
    }
}

/// Fixed colors of meter tracks and pace ticks; the hierarchical `.quaternary` and `.primary` would take the color of
/// the status item around the meter.
private enum MeterColor {
    static let track = Color(nsColor: .quaternaryLabelColor)
    static let tick = Color(nsColor: .labelColor)
}

/// Status bar item of the `usage` widget: a compact meter per window; a click opens `UsageCard`.
struct UsageStatusItem: View {
    let paces: [UsagePace]
    /// Text of the other items of the run, shown after the meter.
    var text: String = ""
    var symbol: String?
    @State private var showsCard = false

    var body: some View {
        Button { showsCard.toggle() } label: {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(UsageText.level(paces).style)
                }
                CompactUsageMeter(paces: paces)
                if !text.isEmpty { Text(text) }
            }
        }
        .buttonStyle(HoverButtonStyle())
        .accessibilityLabel("Usage Limits")
        .accessibilityValue(UsageText.summary(paces))
        .accessibilityHint("Shows usage details")
        .help(UsageText.summary(paces))
        .popover(isPresented: $showsCard, arrowEdge: .top) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                UsageCard(paces: paces, now: context.date)
            }
            // The popover inherits the foreground style of the status item (orange or red at a warning level), and
            // hierarchical styles such as `.secondary` derive from it; the card starts from the label colors instead.
            .foregroundStyle(Color(nsColor: .labelColor), Color(nsColor: .secondaryLabelColor),
                             Color(nsColor: .tertiaryLabelColor))
        }
    }
}

/// Meter per window at status line size, no taller than one line of the status bar font.
struct CompactUsageMeter: View {
    let paces: [UsagePace]
    @Environment(\.usageMeterStyle) private var style

    var body: some View {
        switch style {
        case .bars:
            VStack(spacing: 3) {
                ForEach(paces, id: \.window) { UsageBar(pace: $0, height: 4) }
            }
            .frame(width: 40)
        case .rings:
            HStack(spacing: 4) {
                ForEach(paces, id: \.window) { UsageRing(pace: $0, diameter: 13, lineWidth: 2.5) }
            }
        }
    }
}

/// Capsule filled to the used percentage, with a tick at the expected use.
struct UsageBar: View {
    let pace: UsagePace
    var height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(MeterColor.track)
                Capsule().fill(pace.level.meterColor)
                    .frame(width: pace.used > 0 ? max(height, width * pace.used / 100) : 0)
                if let expected = pace.expected {
                    // Tick overhangs the bar by a point each side, so it reads against an empty and a full bar.
                    Capsule().fill(MeterColor.tick)
                        .frame(width: 1.5, height: height + 2)
                        .offset(x: min(max(width * expected / 100 - 0.75, 0), width - 1.5))
                }
            }
            .frame(height: height)
            .frame(maxHeight: .infinity)
        }
        .frame(height: height + 2)
        .accessibilityHidden(true)
    }
}

/// Ring filled clockwise from the top to the used percentage, with a radial tick at the expected use.
struct UsageRing: View {
    let pace: UsagePace
    var diameter: CGFloat
    var lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(MeterColor.track, lineWidth: lineWidth)
            Circle().trim(from: 0, to: pace.used / 100)
                .stroke(pace.level.meterColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let expected = pace.expected {
                Capsule().fill(MeterColor.tick)
                    .frame(width: 1.5, height: lineWidth + 2)
                    .offset(y: -diameter / 2)
                    .rotationEffect(.degrees(expected / 100 * 360))
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

/// Details of each usage window: use, meter with pace tick, reset, pace and projection.
struct UsageCard: View {
    let paces: [UsagePace]
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(paces.enumerated()), id: \.element.window) { index, pace in
                if index > 0 { Divider() }
                section(pace)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    private func section(_ pace: UsagePace) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(UsageText.title(pace.window)).font(.headline)
                Spacer()
                Text(StatuslineFormat.percent(pace.used))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(pace.level == .normal ? AnyShapeStyle(Color(nsColor: .labelColor)) : pace.level.style)
            }
            UsageBar(pace: pace, height: 6)
                .accessibilityHidden(false)
                .accessibilityElement()
                .accessibilityLabel(UsageText.title(pace.window))
                .accessibilityValue(UsageText.meterValue(pace))
            VStack(alignment: .leading, spacing: 3) {
                ForEach(UsageText.details(pace, now: now), id: \.self) { line in
                    Text(line)
                }
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        }
    }
}

/// Wording of the usage meter, card and accessibility.
enum UsageText {
    static func title(_ window: UsageWindow) -> String {
        switch window {
        case .fiveHour: "5-Hour Limit"
        case .sevenDay: "Weekly Limit"
        }
    }

    static func level(_ paces: [UsagePace]) -> StatuslineLevel { paces.map(\.level).max() ?? .normal }

    /// `8 pts ahead of pace (33% expected)`, `On track (20% expected)`, `12 pts under pace (45% expected)`;
    /// nil without expected use. The delta is in percentage points: a percent sign would read as relative to the pace.
    static func paceText(_ pace: UsagePace) -> String? {
        guard let delta = pace.delta, let expected = pace.expected else { return nil }
        let points = Int(abs(delta).rounded())
        let target = "(\(StatuslineFormat.percent(expected)) expected)"
        if points < 3 { return "On track \(target)" }
        return "\(points) pts \(delta > 0 ? "ahead of" : "under") pace \(target)"
    }

    static func meterValue(_ pace: UsagePace) -> String {
        var value = "\(StatuslineFormat.percent(pace.used)) used"
        if let expected = pace.expected { value += ", \(StatuslineFormat.percent(expected)) expected by now" }
        return value
    }

    /// Lines under the meter of `pace`.
    static func details(_ pace: UsagePace, now: Date) -> [String] {
        guard let resetsAt = pace.resetsAt else { return [paceText(pace), "Reset time unknown"].compactMap(\.self) }
        let clock = clockTime(resetsAt, window: pace.window)
        if pace.hasReset { return ["Reset \(clock)", "New usage arrives with the next response"] }
        var lines = [paceText(pace), "Resets in \(StatuslineFormat.countdown(resetsAt.timeIntervalSince(now))), \(clock)"]
        if let limitReachedAt = pace.limitReachedAt {
            lines.append("At this rate, limit reached in \(StatuslineFormat.countdown(limitReachedAt.timeIntervalSince(now)))")
        } else if let projected = pace.projected {
            lines.append("At this rate, \(StatuslineFormat.percent(projected)) by reset")
        }
        lines.append(basisText(pace.basis))
        return lines.compactMap(\.self)
    }

    /// Note on the time the pace spreads the limit over; nil for the whole window, the default.
    static func basisText(_ basis: UsagePace.Basis) -> String? {
        switch basis {
        case .window: nil
        case .workingHours: "Paced by working hours"
        case .windowWithoutWorkingHours: "Even pace: no working hours in window"
        }
    }

    /// `5-Hour Limit 41% used, 8 pts ahead of pace (33% expected); Weekly Limit 18% used, on track (17% expected)`.
    static func summary(_ paces: [UsagePace]) -> String {
        paces.map { item in
            let pace = paceText(item).map { ", " + $0.prefix(1).lowercased() + $0.dropFirst() } ?? ""
            return "\(title(item.window)) \(StatuslineFormat.percent(item.used)) used\(pace)"
        }
        .joined(separator: "; ")
    }

    /// `at 14:30` within a day, `Thu 14:30` beyond.
    private static func clockTime(_ date: Date, window: UsageWindow) -> String {
        window == .fiveHour
            ? "at " + date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}
