import AppKit
import HerdrKit
import PerfKit
import SwiftUI

/// Built chat views of one window, per split, so showing a recent chat attaches an existing view graph instead of
/// building one.
///
/// Contract:
/// - Per split, keeps the hosting views of the `capacity` most recently shown chats besides the shown one,
///   detached from the window while hidden (no layout, no drawing); a detached view gets the disappear and task
///   cancellation of a removed view. Lives in `WindowModel`, so a split that shows a terminal in between keeps its
///   chats.
/// - `retain(splits:)` drops the views of closed splits.
/// - Hidden views get `isShownInWindow` false, so they freeze their content and timers.
/// - After a chat shows for `preloadDelay` without another switch, the split calls `preload` with the neighbor in the
///   direction of the last switch; a switch cancels a pending preload. The cache builds no view for a neighbor: an
///   off-window build with layout blocks the main thread (up to about a second for a large chat) at a moment the
///   user does not expect; a build on show does the work at the switch, where the user expects a change.
@MainActor
final class ChatViewCache {
    /// Kept chats per split besides the shown one; covers cycling through as many chats in order.
    var capacity = 6
    var preloadDelay: Duration = .seconds(1)
    /// Previous and next agent of `pane` in Herdr order, each nil when absent or not a chat.
    var neighbors: (PaneID) -> (previous: PaneID?, next: PaneID?) = { _ in (nil, nil) }
    /// Loads the conversation of the chat in `pane` without showing it; builds no view.
    var preload: (PaneID) -> Void = { _ in }

    private var splits: [UUID: SplitViews] = [:]

    func views(of split: UUID) -> SplitViews {
        if let views = splits[split] { return views }
        let views = SplitViews(cache: self)
        splits[split] = views
        return views
    }

    func retain(splits kept: Set<UUID>) {
        for id in splits.keys where !kept.contains(id) {
            splits.removeValue(forKey: id)?.removeAll()
        }
    }

    /// Hosting views of one split.
    @MainActor final class SplitViews {
        private unowned let cache: ChatViewCache
        private var hosts: [PaneID: NSHostingView<AnyView>] = [:]
        /// Kept panes, least recently used first.
        private var order: [PaneID] = []
        private var searches: [PaneID: ChatFind] = [:]

        func find(for pane: PaneID) -> ChatFind {
            if let existing = searches[pane] { return existing }
            let search = ChatFind()
            searches[pane] = search
            return search
        }

        private(set) var shown: PaneID?
        private var preload: Task<Void, Never>?
        /// Root view of a pane in the environment of the split, shown or kept hidden; set by the shown host.
        fileprivate var root: ((PaneID, Bool) -> AnyView)?

        fileprivate init(cache: ChatViewCache) {
            self.cache = cache
        }

        fileprivate func show(_ pane: PaneID, in container: NSView) {
            guard let root else { return }
            let host: NSHostingView<AnyView>
            if let kept = hosts[pane] {
                if kept.superview !== container { Perf.event("chat.host.hit", .views) }
                kept.rootView = root(pane, true)
                host = kept
            } else {
                Perf.event("chat.host.build", .views)
                host = makeHost(root(pane, true))
                host.identifier = NSUserInterfaceItemIdentifier("chat \(pane.rawValue)")
                hosts[pane] = host
            }
            use(pane)
            let previous = shown
            if host.superview !== container {
                if let previous, previous != pane, let hidden = hosts[previous] {
                    // Detached first, so freezing the hidden view (`isShownInWindow`) renders nothing in the switch frame.
                    hidden.removeFromSuperview()
                    hidden.rootView = root(previous, false)
                }
                host.frame = container.bounds
                container.addSubview(host)
            }
            if shown != pane { schedulePreload(after: pane, from: previous) }
            shown = pane
        }

        /// The host view left the window (a terminal shows in the split, or the split closed).
        fileprivate func hostDismantled() {
            preload?.cancel()
            if let shown, let hidden = hosts[shown] {
                hidden.removeFromSuperview()
                hidden.rootView = root?(shown, false) ?? hidden.rootView
            }
            shown = nil
        }

        fileprivate func removeAll() {
            preload?.cancel()
            hosts.values.forEach { $0.removeFromSuperview() }
            hosts = [:]
            order = []
            shown = nil
        }

        private func makeHost(_ root: AnyView) -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            return host
        }

        private func use(_ pane: PaneID) {
            order.removeAll { $0 == pane }
            order.append(pane)
            while order.count > cache.capacity + 1 {
                let evicted = order.removeFirst()
                searches[evicted] = nil
                hosts.removeValue(forKey: evicted)?.removeFromSuperview()
            }
        }

        /// Preloads the neighbor in the direction of the last switch (the next agent after a switch from the previous
        /// one, and the reverse), else the next agent.
        private func schedulePreload(after pane: PaneID, from previous: PaneID?) {
            preload?.cancel()
            let delay = cache.preloadDelay
            preload = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.shown == pane else { return }
                let around = self.cache.neighbors(pane)
                let ahead = previous != nil && previous == around.next ? around.previous : around.next
                if let ahead, ahead != pane { self.cache.preload(ahead) }
            }
        }
    }
}

/// Shows the chat of `pane` from the `ChatViewCache` views of one split.
struct CachedChatHost<Content: View>: NSViewRepresentable {
    let pane: PaneID
    let views: ChatViewCache.SplitViews
    @ViewBuilder let content: (PaneID) -> Content

    func makeCoordinator() -> ChatViewCache.SplitViews { views }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.autoresizesSubviews = true
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let environment = context.environment
        let content = content
        views.root = { pane, shown in
            AnyView(content(pane).environment(\.self, environment).environment(\.isShownInWindow, shown))
        }
        views.show(pane, in: container)
    }

    static func dismantleNSView(_ container: NSView, coordinator views: ChatViewCache.SplitViews) {
        views.hostDismantled()
    }
}
