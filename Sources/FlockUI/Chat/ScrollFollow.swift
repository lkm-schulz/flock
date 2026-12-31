import AgentKit
import CoreGraphics
import SwiftUI

/// Vertical scroll geometry of the transcript, in points.
struct ScrollEdge: Equatable {
    /// Distance from the end within which the list counts as at the bottom.
    static let tolerance: CGFloat = 24
    /// Distance from the end within which the list shows its end exactly.
    static let endTolerance: CGFloat = 1

    var offset: CGFloat
    var contentHeight: CGFloat
    /// Height of the scroll view, including the areas under the insets.
    var containerHeight: CGFloat
    var insetTop: CGFloat = 0
    var insetBottom: CGFloat = 0

    /// Content and insets fit the container, so the list cannot scroll and rests at its top inset.
    var fits: Bool { contentHeight + insetTop + insetBottom <= containerHeight }

    /// Points between the visible end and the end of the content plus bottom inset (a safe area bar).
    var distanceToBottom: CGFloat { contentHeight + insetBottom - containerHeight - offset }

    var isAtBottom: Bool { fits || distanceToBottom <= Self.tolerance }

    /// The list shows its end exactly (within `endTolerance`), where a list that follows the end rests.
    var isAtEnd: Bool { fits || distanceToBottom <= Self.endTolerance }

    /// Content offset after `scroll` by `steps`, clamped between the top (offset `-insetTop`) and the bottom.
    func offset(after scroll: ChatScroll, steps: KeyScrollSteps) -> CGFloat {
        let top = -insetTop
        let bottom = max(top, contentHeight + insetBottom - containerHeight)
        let line = steps.clampedLine
        let page = max(line, max(0, containerHeight - insetTop - insetBottom) * steps.clampedPageFraction)
        let target: CGFloat = switch scroll {
        case .lineUp: offset - line
        case .lineDown: offset + line
        case .halfPageUp: offset - page / 2
        case .halfPageDown: offset + page / 2
        case .pageUp: offset - page
        case .pageDown: offset + page
        case .top: top
        case .bottom: bottom
        }
        return min(max(target, top), bottom)
    }

    /// Whether a key scroll to content offset `target` has ended: the list arrived there, or `target` lies outside the
    /// scroll range after the content shrank.
    func keyScrollEnded(at target: CGFloat) -> Bool {
        let bottom = max(-insetTop, contentHeight + insetBottom - containerHeight)
        return abs(offset - target) < 1 || target < -insetTop || target > bottom
    }

    /// `offset(after:)` as the y of `ScrollPosition.scrollTo(y:)`, which sets content offset y - insetTop
    /// (measured on macOS 26).
    func scrollPositionY(after scroll: ChatScroll, steps: KeyScrollSteps) -> CGFloat {
        offset(after: scroll, steps: steps) + insetTop
    }
}

/// Distances of the chat key scrolls (`ChatScroll`), set in Settings. The key repeat rate is the macOS keyboard setting.
struct KeyScrollSteps: Equatable {
    /// The lower bound exceeds `ScrollEdge.tolerance`: a shorter line up from the bottom would land at the bottom and
    /// keep following.
    static let lineRange: ClosedRange<CGFloat> = 30...200
    static let pageFractionRange: ClosedRange<CGFloat> = 0.5...1
    static let standard = KeyScrollSteps(line: 40, pageFraction: 0.9)

    /// Line step, in points.
    var line: CGFloat
    /// Page step as a fraction of the height visible between the bars, at least one line; a half page is half of it.
    var pageFraction: CGFloat

    var clampedLine: CGFloat { min(max(line, Self.lineRange.lowerBound), Self.lineRange.upperBound) }
    var clampedPageFraction: CGFloat {
        min(max(pageFraction, Self.pageFractionRange.lowerBound), Self.pageFractionRange.upperBound)
    }
}

extension ScrollEdge {
    /// `ScrollGeometry.containerSize` excludes the content insets on macOS 26 (measured: 669 pt container, insets 52 and
    /// 79 pt, in an 800 pt scroll view whose bottom offset is content height + 79 - 800).
    init(_ geometry: ScrollGeometry) {
        let insets = geometry.contentInsets
        self.init(
            offset: geometry.contentOffset.y, contentHeight: geometry.contentSize.height,
            containerHeight: geometry.containerSize.height + insets.top + insets.bottom,
            insetTop: insets.top, insetBottom: insets.bottom
        )
    }
}

/// Whether the transcript follows new content, and when it scrolls to keep following. Pure.
///
/// Only user scrolling leaves the bottom: content growth also moves the end away and must not read as scrolled
/// away. Any geometry at the bottom (user scrolling, content shrinking, a resize) returns to following. The bottom
/// tolerance decides whether the list follows. A following list scrolls to the end when the end lies beyond the
/// tolerance, and to the exact end when the content or bottom bar grows. Within the tolerance, user scrolling,
/// key scrolling, and window resizes preserve the offset.
enum ScrollFollowPolicy {
    struct Step: Equatable {
        var isAtBottom: Bool
        var scrollToBottom: Bool
    }

    /// `previous` is the geometry of the last step, an empty edge before the first show, so the first show counts as
    /// content growth. `keyScrollTarget` is the content offset an animated key scroll is heading to: on its way the
    /// list passes offsets near the bottom, which must neither resume nor end following.
    static func step(
        isAtBottom: Bool, edge: ScrollEdge, previous: ScrollEdge, userScrolling: Bool, keyScrollTarget: CGFloat? = nil
    ) -> Step {
        if !userScrolling, keyScrollTarget != nil { return Step(isAtBottom: isAtBottom, scrollToBottom: false) }
        if userScrolling { return Step(isAtBottom: edge.isAtBottom, scrollToBottom: false) }
        if !edge.isAtBottom { return Step(isAtBottom: isAtBottom, scrollToBottom: isAtBottom) }
        // Content that grows past the end by less than the tolerance (a first show whose transcript outgrows the scroll
        // view just so) otherwise leaves its last line under the bottom bar. Snapping on any other geometry change
        // moved a key scroll or user scroll that came to rest near the end.
        let grew = edge.contentHeight > previous.contentHeight || edge.insetBottom > previous.insetBottom
        return Step(isAtBottom: true, scrollToBottom: isAtBottom && grew && !edge.isAtEnd)
    }

    /// Follow decision after a scroll phase change: the end of a user scroll decides by `edge`; any other change keeps
    /// `isAtBottom`. A key scroll animates (phase `animating`) from the bottom: deciding by the edge at its start
    /// resumed following, and the list snapped back to the bottom on arrival.
    static func isAtBottom(_ isAtBottom: Bool, edge: ScrollEdge, userScrollEnded: Bool) -> Bool {
        userScrollEnded ? edge.isAtBottom : isAtBottom
    }

    /// Step for a key scroll to `offset`: a key counts as user scrolling, so following ends unless the target is the
    /// bottom.
    static func step(keyScrollTo offset: CGFloat, edge: ScrollEdge) -> Step {
        var target = edge
        target.offset = offset
        return Step(isAtBottom: target.isAtBottom, scrollToBottom: false)
    }
}

/// Scroll state of a transcript read on every scroll frame; a plain class so that updates do not re-render the view.
@MainActor
final class ScrollFollow {
    /// Geometry of the last scroll geometry change; empty before the first show.
    var edge = ScrollEdge(offset: 0, contentHeight: 0, containerHeight: 0)
    var isUserScrolling = false
    /// Content offset of the key scroll in flight; nil once the list arrives there.
    var keyScrollTarget: CGFloat?
    private var endScrollScheduled = false

    /// Calls `scroll` on the next main queue turn, at most one call pending, unless by then `follows` returns false, the
    /// user or a key scroll moves the list, or the list shows its end. Scrolling from inside the geometry callback laid
    /// out the lazy list again in the same pass, and each row measured at the end changed the geometry again: up to
    /// hundreds of layout passes in one run-loop slice (hangs of seconds on pane switches with splits).
    func scrollToEnd(while follows: @escaping @MainActor () -> Bool, scroll: @escaping @MainActor () -> Void) {
        guard !endScrollScheduled else { return }
        endScrollScheduled = true
        DispatchQueue.main.async { [self] in
            endScrollScheduled = false
            guard follows(), !isUserScrolling, keyScrollTarget == nil, !edge.isAtEnd else { return }
            scroll()
        }
    }
}

extension ScrollPhase {
    var isUserScrolling: Bool { self == .tracking || self == .interacting || self == .decelerating }
}

extension View {
    /// Opens a transcript scroll view at its end and keeps the end in place when the content size changes.
    /// Content shorter than the scroll view stays at the top: bottom alignment (`ScrollAnchorRole.alignment`) pads the
    /// content to exactly the height of the scroll view, and with legacy scroll bars the autohiding scroller then
    /// shows and hides on every frame, as each change of the content width moves the padding.
    /// With `followsEnd` false (a transcript window anchored at its start), size changes keep the top in place instead,
    /// so blocks joining below the visible ones move nothing.
    func transcriptScrollAnchor(followsEnd: Bool = true) -> some View {
        defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(followsEnd ? .bottom : .top, for: .sizeChanges)
    }

    /// Edge effects of a transcript scroll view: hard at the top, soft at the bottom.
    /// macOS 26 draws the edge effect from each scroll view, not from the toolbar, so every transcript sets the styles
    /// itself. Under the AppKit window toolbar the automatic top style resolves to soft, a light blur that leaves
    /// transcript lines legible behind the split title; hard backs the toolbar band and draws the divider. The soft
    /// bottom edge fades the transcript under the bottom bar without a dividing line (docs/design-rationale.md).
    func transcriptScrollEdges() -> some View {
        scrollEdgeEffectStyle(.hard, for: .top).scrollEdgeEffectStyle(.soft, for: .bottom)
    }
}

extension View {
    /// Backs the toolbar band above content without a scroll view (the terminal mirror) with the hard top scroll edge
    /// of a transcript, over the split `background`.
    /// The band takes its look from the scroll edge effect of a scroll view under the toolbar; without one, the band
    /// showed the bare toolbar, lighter in dark mode than the band over a transcript beside it.
    func toolbarBandBacking(_ background: Color?) -> some View {
        self.background { ToolbarBandScrollView(background: background).ignoresSafeArea() }
    }
}

/// Empty, non-scrolling scroll view over `background`, hosted like a transcript (`CachedChatHost`): in its own
/// autoresizing `NSHostingView`. A scroll view in the shell hosting view drew no edge effect under the AppKit toolbar,
/// and the terminal mirror inside a scroll view looped on constraint updates (docs/design-rationale.md).
private struct ToolbarBandScrollView: NSViewRepresentable {
    let background: Color?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.autoresizesSubviews = true
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.identifier = NSUserInterfaceItemIdentifier("terminal toolbar band")
        container.addSubview(host)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        (container.subviews.first as? NSHostingView<AnyView>)?.rootView = content
    }

    private var content: AnyView {
        AnyView(
            ScrollView { Color.clear.frame(height: 1) }
                .scrollDisabled(true)
                .transcriptScrollEdges()
                .background((background ?? .clear).ignoresSafeArea())
        )
    }
}
