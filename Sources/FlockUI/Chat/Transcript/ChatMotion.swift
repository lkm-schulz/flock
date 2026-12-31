import AgentKit
import SwiftUI

enum ChatMotion {
    static let duration = 0.15
    static let animation = Animation.easeOut(duration: duration)
    static let bubbleDuration = 0.14
    static let bubble = Animation.easeOut(duration: bubbleDuration)
    static let commentary = Animation.easeOut(duration: 0.2)
    static let lift: CGFloat = 5
    // Invert the spring overshoot ratio so long tool histories settle within three points.
    static func fold(distance: CGFloat) -> Animation {
        let decay = log(max(1, Double(distance) / 3))
        let damping = max(0.8, decay / hypot(.pi, decay))
        return .spring(response: 0.34, dampingFraction: damping, blendDuration: 0)
    }

    @MainActor static let transition = AnyTransition.asymmetric(
        insertion: .opacity.combined(with: .offset(y: lift)), removal: .identity
    )
}

extension EnvironmentValues {
    @Entry var finishingTurnID: String?
    @Entry var reserveReplyTime = false
    @Entry var fadeWorkingRow = false
    @Entry var liveChatMotion = false
    @Entry var chatArrivals: ChatArrivals?
}

/// A short window lets SwiftUI coalesce multiple feed updates before mounting a row.
@MainActor
final class ChatArrivals {
    private var times: [String: ContinuousClock.Instant] = [:]
    private var removedReplies: [(id: String, text: String)] = []
    var unframedReply: String?
    private(set) var latest: ContinuousClock.Instant?

    // Several trailing notes can become a single reply. The last note was the one still streaming.
    func continuesReply(_ ids: [String]) -> Bool {
        guard let unframedReply else { return false }
        return ids.contains(unframedReply)
    }

    func reset() {
        times.removeAll()
        removedReplies.removeAll()
        unframedReply = nil
        latest = nil
    }

    // Claude removes a provisional reply before inserting the saved text with a different ID.
    func willRemove(_ ids: Set<String>, from items: [ConversationItem]) {
        for item in items where item.isProvisional && ids.contains(item.id) {
            if case let .assistantText(text) = item.content, !text.isEmpty { removedReplies.append((item.id, text)) }
        }
    }

    func record(_ items: ArraySlice<ConversationItem>, now: ContinuousClock.Instant = .now) {
        latest = now
        guard !items.isEmpty else { return }
        times = times.filter { now - $0.value < .seconds(ChatMotion.duration) }
        for item in items {
            if !item.isProvisional, case let .assistantText(text) = item.content,
               let index = removedReplies.firstIndex(where: { text.hasPrefix($0.text) }) {
                let removed = removedReplies.remove(at: index)
                if removed.id == unframedReply { unframedReply = item.id }
                times[item.id] = nil
            } else {
                times[item.id] = now
            }
        }
        removedReplies.removeAll()
    }

    func isNew(_ id: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let time = times[id] else { return false }
        return now - time < .seconds(ChatMotion.duration)
    }
}

struct ChatArrival: ViewModifier {
    let id: String?
    var fadeOnly = false
    var lift = ChatMotion.lift
    var animation = ChatMotion.animation
    @Environment(\.chatArrivals) private var arrivals
    @State private var settled = false

    func body(content: Content) -> some View {
        let entering = !settled && (fadeOnly || id.map { arrivals?.isNew($0) == true } == true)
        content
            .opacity(entering ? 0 : 1)
            .offset(y: entering && !fadeOnly ? lift : 0)
            .onAppear {
                guard entering else { settled = true; return }
                withAnimation(animation) { settled = true }
            }
    }
}

struct CommentaryDimming: ViewModifier {
    let id: String
    let dimmed: Bool
    @Environment(\.chatArrivals) private var arrivals
    @State private var appeared = false

    func body(content: Content) -> some View {
        // A tool and the saved note can arrive together, replacing the streaming row in one update.
        let continuing = arrivals?.unframedReply == id
        content
            .opacity(dimmed && (appeared || !continuing) ? MarkdownPalette.secondaryOpacity : 1)
            .animation(arrivals == nil ? nil : ChatMotion.commentary, value: dimmed)
            .onAppear {
                withAnimation(continuing ? ChatMotion.commentary : nil) { appeared = true }
            }
    }
}

// A periodic TimelineView can lay out the entire hosting view at display refresh rate.
// Publish one phase per tick so adjacent wheels always change in the same update.
@MainActor @Observable
final class SpinnerClock {
    private(set) var phase = 0
    @ObservationIgnored private var readers = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    private let start = ContinuousClock.now

    func appear() {
        readers += 1
        guard readers == 1 else { return }
        task = Task { [weak self, start] in
            let interval = Duration.milliseconds(125)
            while !Task.isCancelled {
                guard let self else { return }
                let tick = Int(start.duration(to: .now) / interval)
                phase = tick % 8
                do { try await Task.sleep(until: start + interval * (tick + 1)) }
                catch { return }
            }
        }
    }

    func disappear() {
        readers -= 1
        if readers == 0 {
            task?.cancel()
            task = nil
        }
    }
}

struct ChatSpinner: View {
    @Environment(\.isShownInWindow) private var isShown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var size: CGFloat = 12

    private static let clock = SpinnerClock()

    var body: some View {
        Group {
            if isShown && !reduceMotion {
                wheel(phase: Self.clock.phase)
                    .onAppear { Self.clock.appear() }
                    .onDisappear { Self.clock.disappear() }
            } else {
                wheel(phase: 0)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("In progress")
    }

    private func wheel(phase: Int) -> some View {
        Canvas { context, bounds in
            context.translateBy(x: bounds.width / 2, y: bounds.height / 2)
            context.scaleBy(x: bounds.width / 12, y: bounds.height / 12)
            let spoke = Path(roundedRect: CGRect(x: -0.8, y: -6, width: 1.6, height: 3.6), cornerRadius: 0.8)
            for index in 0..<8 {
                context.opacity = 0.15 + 0.1 * Double((index - phase + 8) % 8)
                context.fill(spoke, with: .foreground)
                context.rotate(by: .degrees(45))
            }
        }
        .foregroundStyle(.secondary)
    }
}
