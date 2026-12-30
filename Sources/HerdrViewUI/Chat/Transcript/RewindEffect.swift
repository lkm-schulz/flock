import AgentKit
import SwiftUI

extension EnvironmentValues {
    @Entry var measuringRewind: String?
}

struct RewindFrames: SwiftUI.PreferenceKey {
    enum Key: Hashable {
        case viewport, row(String), bubble(String)
    }

    static let space = "rewindTranscript"
    static let defaultValue: [Key: CGRect] = [:]

    static func reduce(value: inout [Key: CGRect], nextValue: () -> [Key: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct RewindBounds: View {
    let key: RewindFrames.Key

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: RewindFrames.self, value: [key: proxy.frame(in: .named(RewindFrames.space))])
        }
    }
}

struct RewindBubbleBounds: View {
    @Environment(\.measuringRewind) private var id

    var body: some View {
        if let id { RewindBounds(key: .bubble(id)) }
    }
}

struct RewindEffect {
    // Keep the original rows mounted even if the feed truncates before the rewind call returns.
    let blocks: [ConversationBlock]
    let target: String
    var succeeded = false
    var plan: Plan?

    struct Plan {
        let steps: [String: Step]
        let travel: CGFloat
        let distant: Bool

        func scrollY(from edge: ScrollEdge) -> CGFloat {
            max(0, edge.offset + edge.insetTop - travel)
        }
    }

    @Observable final class Step {
        let anchor: UnitPoint
        let delay: TimeInterval
        var disappearing = false

        init(anchor: UnitPoint, delay: TimeInterval) {
            self.anchor = anchor
            self.delay = delay
        }
    }

    func layout(in frames: [RewindFrames.Key: CGRect], bottomGap: CGFloat) -> Plan? {
        guard let viewport = frames[.viewport] else { return nil }
        let steps = sequence(in: frames)
        // Align the end of the retained transcript with the composer before releasing the old rows.
        if let row = frames[.row(target)], row.minY >= viewport.minY {
            return Plan(steps: steps, travel: max(0, viewport.maxY - row.minY - bottomGap), distant: false)
        }
        // Never scroll through pages of unrelated history to reach an unmounted target.
        return Plan(steps: steps, travel: min(viewport.height * RewindMotion.travelFraction, RewindMotion.maxTravel), distant: true)
    }

    private func sequence(in frames: [RewindFrames.Key: CGRect]) -> [String: Step] {
        guard let viewport = frames[.viewport], let start = blocks.lastIndex(where: { $0.id == target }) else { return [:] }
        var visible: [(String, UnitPoint)] = []
        for block in blocks[start...].reversed() {
            guard let row = frames[.row(block.id)], !row.isEmpty else { continue }
            let area = (frames[.bubble(block.id)] ?? row).intersection(viewport)
            guard !area.isEmpty else { continue }
            let anchor = UnitPoint(x: (area.midX - row.minX) / row.width, y: (area.midY - row.minY) / row.height)
            visible.append((block.id, anchor))
        }
        let interval = min(RewindMotion.stagger, RewindMotion.maxStagger / Double(max(1, visible.count - 1)))
        var result: [String: Step] = [:]
        for (index, entry) in visible.enumerated() {
            result[entry.0] = Step(anchor: entry.1, delay: Double(index) * interval)
        }
        return result
    }
}

enum RewindMotion {
    static let stagger = 0.022
    static let maxStagger = 0.09
    static let fade = 0.25
    static let travel = 0.38
    static let reveal = 0.18
    static let travelFraction: CGFloat = 0.16
    static let maxTravel: CGFloat = 84
    static let composerLayout = Duration.milliseconds(34)
    static let historyLayout = Duration.milliseconds(67)
    static let scale: CGFloat = 0.96
}

struct RewindRow: ViewModifier {
    let step: RewindEffect.Step?
    let rewinding: Bool

    func body(content: Content) -> some View {
        let fading = step?.disappearing == true
        content
            // The scroll and fade animate outside the text layout, including for newly mounted rows.
            .transaction { transaction in
                if rewinding {
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
            }
            .scaleEffect(fading ? RewindMotion.scale : 1, anchor: step?.anchor ?? .center)
            .opacity(fading ? 0 : 1)
    }
}
