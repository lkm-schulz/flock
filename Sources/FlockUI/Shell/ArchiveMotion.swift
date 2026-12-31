import HerdrKit
import SwiftUI

/// Keep only the sidebar on its previous layout while archived rows pop. New rows, moves,
/// and workspace changes take precedence over an animation in progress.
struct ArchiveMotion {
    static let hold = Duration.milliseconds(375)
    static let overlayLifetime = Duration.milliseconds(505)

    var previous = SessionSnapshot.empty

    func removals(in next: SessionSnapshot, reduceMotion: Bool) -> Set<PaneID> {
        guard !reduceMotion, previous.panes.count > next.panes.count,
              previous.workspaces.map(\.id) == next.workspaces.map(\.id) else { return [] }
        let remaining = Set(next.panes.map(\.id))
        let survivors = previous.panes.filter { remaining.contains($0.id) }
        guard survivors.elementsEqual(next.panes, by: { $0.id == $1.id && $0.workspaceID == $1.workspaceID }) else { return [] }
        return Set(previous.panes.map(\.id)).subtracting(remaining)
    }
}

@MainActor
final class ArchiveBounce {
    private var origins: [ObjectIdentifier: CGFloat] = [:]

    // AppKit uses its standard easing for row moves even in a SwiftUI spring transaction.
    // Add only the overshoot to the native movement, based on the distance each row traveled.
    func prepare(in outline: NSOutlineView?) {
        origins.removeAll()
        outline?.enumerateAvailableRowViews { row, _ in
            self.origins[ObjectIdentifier(row)] = row.frame.minY
        }
    }

    func apply(to outline: NSOutlineView?, playful: Bool) {
        guard !origins.isEmpty else { return }
        defer { origins.removeAll() }
        outline?.enumerateAvailableRowViews { row, _ in
            guard let from = self.origins[ObjectIdentifier(row)], let layer = row.layer else { return }
            let distance = from - row.frame.minY
            guard distance > 0 else { return }
            let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
            bounce.isAdditive = true
            bounce.duration = playful ? 0.465 : 0.36
            bounce.values = [0, 0, -min(distance * 0.05, 6), 0]
            bounce.keyTimes = [0, 0.14, 0.48, 1]
            bounce.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
            layer.add(bounce, forKey: "archiveBounce")
        }
    }
}

struct ArchivePop: View {
    var id: PaneID { row.pane.id }
    let row: PaneRow
    let frame: CGRect
    let start: Date
    // Keep particle positions stable across frames, with a different pattern for each archived row.
    private let dust = (0..<DustParticle.count).map { DustParticle(index: $0) }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(start)
            let progress = smoothStep(elapsed / 0.34)
            let scale = 1 - 0.09 * progress
            ZStack {
                row
                    .frame(width: frame.width, height: frame.height)
                    .background { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.2)).padding(-4) }
                    .scaleEffect(scale)
                    .opacity(1 - progress)
                Canvas { context, size in
                    context.translateBy(x: size.width / 2, y: size.height / 2)
                    for particle in dust {
                        particle.draw(in: &context, row: frame.size, scale: scale, elapsed: elapsed)
                    }
                }
                .frame(width: frame.width + 40, height: frame.height + 48)
            }
        }
        .position(x: frame.midX, y: frame.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private func smoothStep(_ value: Double) -> Double {
    let t = min(1, max(0, value))
    return t * t * (3 - 2 * t)
}

private struct DustParticle {
    static let count = 100
    private static let gradient = Gradient(colors: [.gray.opacity(0.46), .gray.opacity(0.24), .clear])

    let index: Int
    let offset = Double.random(in: 0...1)
    let height = Double.random(in: -0.5...0.5)
    let delay = Double.random(in: 0...1)
    let lifetime = Double.random(in: 0...1)
    let radius = Double.random(in: 4.5...10.5)
    let drift = Double.random(in: -6...6)

    func draw(in context: inout GraphicsContext, row: CGSize, scale: Double, elapsed: TimeInterval) {
        let age = (elapsed - 0.104 - 0.078 * delay) / (0.232 + 0.088 * lifetime)
        guard age > 0, age < 1 else { return }
        let spread = 1 - pow(1 - age, 3)
        let pull = 0.12 * smoothStep((elapsed - 0.17 - 0.032 * delay) / 0.19) * (0.8 + 0.4 * lifetime)
        let x = (Double(index) + offset) / Double(Self.count) - 0.5
        let y = height * (1 - 0.3 * abs(x))
        let center = CGPoint(
            x: x * row.width * scale * (1 - pull) + drift * spread,
            y: y * row.height * scale * (1 - 0.55 * pull) + (offset - 0.5) * 7 * spread - 7 * age * age
        )
        let opacity = pow(sin(.pi * age), 1.35)
        let size = radius * (0.5 + 0.65 * spread)
        context.opacity = opacity * 0.49 * (1 - 0.65 * pull)
        context.fill(circle(center, radius: size), with: .radialGradient(
            Self.gradient, center: center, startRadius: 0, endRadius: size
        ))
        if index.isMultiple(of: 3) {
            context.opacity = opacity * 0.48
            let grain = CGPoint(x: center.x + 5 * height, y: center.y + drift * 0.3)
            context.fill(circle(grain, radius: (0.85 + drift / 15) * (1 - age * 0.66)), with: .color(.gray))
        }
    }

    private func circle(_ center: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}
