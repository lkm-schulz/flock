import HerdrKit
import PerfKit

/// Pane-switch measurements, from the layout change that puts a pane into a split to that pane on screen.
///
/// - `pane.switch`: layout change to the first committed frame of the new pane view (`appeared`).
/// - `pane.switch.content`: layout change to the first committed frame with the content of the pane: the first
///   transcript batch of a chat, the first frame of a terminal mirror (`contentShown`).
/// - `pane.switch.chat`, `pane.switch.terminal`: `pane.switch.content` per kind of pane view.
///
/// A pane that switches again before its views report starts over; a report without a pending switch (window
/// restoration, a view that appears again) records nothing.
@MainActor
enum PaneSwitchProbe {
    private static var pending: [PaneID: (view: PerfInterval?, content: PerfInterval?, kind: PerfInterval?)] = [:]

    /// `chat`: the pane shows as a chat, otherwise as a terminal mirror.
    static func began(_ pane: PaneID, chat: Bool) {
        pending[pane] = (
            Perf.begin("pane.switch", .pane), Perf.begin("pane.switch.content", .pane),
            chat ? Perf.begin("pane.switch.chat", .pane) : Perf.begin("pane.switch.terminal", .pane)
        )
    }

    static func appeared(_ pane: PaneID) {
        guard let interval = pending[pane]?.view else { return }
        pending[pane]?.view = nil
        finish(interval, pane)
    }

    static func contentShown(_ pane: PaneID) {
        guard let interval = pending[pane]?.content else { return }
        let kind = pending[pane]?.kind
        pending[pane]?.content = nil
        pending[pane]?.kind = nil
        if let kind { MainRunLoop.afterCommit { Perf.end(kind) } }
        finish(interval, pane)
    }

    private static func finish(_ interval: PerfInterval, _ pane: PaneID) {
        if pending[pane]?.view == nil, pending[pane]?.content == nil { pending[pane] = nil }
        MainRunLoop.afterCommit { Perf.end(interval) }
    }
}
