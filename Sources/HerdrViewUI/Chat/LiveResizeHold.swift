import AppKit
import SwiftUI

extension View {
    /// Keeps the width of a transcript column during a live resize and lays the column out at the new width once the
    /// resize ends; centers the column in the offered width otherwise.
    ///
    /// AppKit brackets window resize drags, split view divider drags (sidebar and splits), animated window frame
    /// changes and the animated sidebar toggle with `viewWillStartLiveResize` and `viewDidEndLiveResize`. Re-wrapping
    /// every row of every shown chat on each frame of these cost up to several hundred milliseconds per frame with
    /// three chat splits. While the width is held, the column keeps its line breaks and stays centered; once wider
    /// than the offered width, it sits at the leading edge and the scroll view clips its trailing part.
    func holdsWidthDuringLiveResize(rewinding: Bool = false) -> some View {
        modifier(LiveResizeHold(rewinding: rewinding))
    }
}

private struct LiveResizeHold: ViewModifier {
    let rewinding: Bool

    /// Width of the column, updated on every layout without invalidating the view.
    @State private var latest = LatestWidth()
    @State private var held: CGFloat?

    func body(content: Content) -> some View {
        // Keep the same line breaks as the composer returns and older rows enter the viewport.
        let rewindWidth = rewinding && latest.width > 0 ? latest.width : nil
        TranscriptColumnLayout(heldWidth: held ?? rewindWidth) {
            content.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { latest.width = $0 }
        }
        .background {
            LiveResizeReader { resizing in
                // A column not laid out yet has no width to hold.
                held = resizing && latest.width > 0 ? latest.width : nil
            }
        }
    }

    /// Plain reference, so a width change during layout schedules no view update.
    private final class LatestWidth {
        var width: CGFloat = 0
    }
}

/// Takes the offered width and places its one subview in it: offered `heldWidth` when set, else the offered width;
/// centered when it fits, at the leading edge when wider. One layout for both states keeps the identity of the
/// transcript, so starting or ending a resize rebuilds no row.
struct TranscriptColumnLayout: Layout {
    var heldWidth: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let column = subviews.first else { return .zero }
        let size = column.sizeThatFits(columnProposal(width: proposal.width, height: proposal.height))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let column = subviews.first else { return }
        let offered = columnProposal(width: bounds.width, height: proposal.height)
        let width = column.dimensions(in: offered).width
        column.place(at: CGPoint(x: bounds.minX + Self.inset(column: width, in: bounds.width), y: bounds.minY), proposal: offered)
    }

    /// Leading inset of a column `column` wide in `width`: centered when it fits, zero when it is wider.
    static func inset(column: CGFloat, in width: CGFloat) -> CGFloat {
        max(0, (width - column) / 2)
    }

    private func columnProposal(width: CGFloat?, height: CGFloat?) -> ProposedViewSize {
        ProposedViewSize(width: heldWidth ?? width, height: height)
    }
}

/// Zero-content AppKit view that reports the start (`true`) and end (`false`) of each live resize it takes part in.
/// A view leaving its window ends a running resize, since it gets no end call once detached.
private struct LiveResizeReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView {
        ReaderView()
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var resizing = false

        override func viewWillStartLiveResize() {
            super.viewWillStartLiveResize()
            set(true)
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            set(false)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { set(false) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func set(_ value: Bool) {
            guard value != resizing else { return }
            resizing = value
            onChange?(value)
        }
    }
}
