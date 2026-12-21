import Observation

/// The agent of each pane of the latest `SessionSnapshot`, observable per pane.
///
/// Contract:
/// - Isolation: `@MainActor`.
/// - `agent(in:)` returns `SessionSnapshot.agent(in:)` of the snapshot of the latest `update`; observation tracks only
///   the agent of that pane, so a reader updates when that agent changes and stays put when another pane changes.
/// - `update` notifies only the readers of panes whose agent changed (`Agent` equality, so any field counts).
/// - A pane keeps its cell after it leaves the snapshot: a reader of a pane that comes back sees the new agent.
@MainActor
public final class PaneAgents {
    @Observable fileprivate final class Cell {
        var agent: Agent?

        init(agent: Agent?) {
            self.agent = agent
        }
    }

    private var snapshot: SessionSnapshot
    private var cells: [PaneID: Cell] = [:]

    public init(_ snapshot: SessionSnapshot = .empty) {
        self.snapshot = snapshot
    }

    public func agent(in pane: PaneID) -> Agent? {
        if let cell = cells[pane] { return cell.agent }
        let cell = Cell(agent: snapshot.agent(in: pane))
        cells[pane] = cell
        return cell.agent
    }

    public func update(_ snapshot: SessionSnapshot) {
        self.snapshot = snapshot
        for (pane, cell) in cells {
            let agent = snapshot.agent(in: pane)
            if cell.agent != agent { cell.agent = agent }
        }
    }
}
