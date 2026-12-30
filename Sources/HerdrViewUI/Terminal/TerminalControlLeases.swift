import HerdrKit
import Observation
import ShellKit
import SwiftUI

/// Which terminal mirror holds the Herdr control session of each pane (`PaneControlLeases`). Herdr allows one control
/// client per pane, and a control client resizes the pane for every client; mirrors without the lease observe
/// read-only instead.
///
/// Control follows focus: the mirror in the split controlling its pane (`SplitLayout.controllingSplit(of:)`) wants
/// control, and in the attended window it claims control from a mirror of another window. A mirror that loses the
/// lease closes its session, which restores the pane size; the next holder opens its session only after that close
/// (`awaitClosedSessions`), so two control sessions never overlap and the next holder measures the restored size.
@MainActor @Observable
final class TerminalControlLeases {
    private var table = PaneControlLeases<UUID>()
    /// Closes of control sessions that ended, per pane, chained so one task covers every close still running.
    @ObservationIgnored private var closing: [PaneID: Task<Void, Never>] = [:]

    /// Whether `mirror` may control `pane` now: no other mirror holds or claims the lease.
    func mayControl(_ pane: PaneID, _ mirror: UUID) -> Bool { table.mayControl(pane, mirror) }

    /// Takes the lease of `pane` for `mirror`; true on success.
    func acquire(_ pane: PaneID, for mirror: UUID) -> Bool { table.acquire(pane, for: mirror) }

    /// Ends the lease of `mirror`. `close` is the close of its control session, which the next holder awaits.
    func release(_ pane: PaneID, by mirror: UUID, closing close: Task<Void, Never>?) {
        guard table.holder(of: pane) == mirror else { return }
        if let close {
            let previous = closing[pane]
            closing[pane] = Task {
                await previous?.value
                await close.value
            }
        }
        table.release(pane, by: mirror)
    }

    /// Returns once every control session of `pane` that ended has closed.
    func awaitClosedSessions(of pane: PaneID) async {
        await closing[pane]?.value
    }

    func claim(_ pane: PaneID, for mirror: UUID) { table.claim(pane, for: mirror) }
    func withdraw(_ pane: PaneID, by mirror: UUID) { table.withdraw(pane, by: mirror) }
}
