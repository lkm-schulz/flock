import AgentKit
import HerdrKit

extension Catalog {
    // The shell collapses single-pane tabs. Keep both IDs stable across moves, renames, and agent reconnects.
    package var shellSnapshot: SessionSnapshot {
        var result = SessionSnapshot.empty
        for (index, space) in openWorkspaces.enumerated() {
            let workspace = WorkspaceID(rawValue: space.id)
            let sessions = space.openSessions
            let statuses = sessions.map(\.agentStatus)
            result.workspaces.append(.init(
                id: workspace, number: index + 1, label: space.name, paneCount: sessions.count, tabCount: sessions.count,
                activeTabID: TabID(rawValue: sessions.first?.id ?? ""), agentStatus: .aggregate(statuses)
            ))
            for (position, session) in sessions.enumerated() {
                let pane = PaneID(rawValue: session.id)
                let tab = TabID(rawValue: session.id)
                let terminal = TerminalID(rawValue: session.handoffTerminalID ?? (session.provider == nil ? session.terminalID : session.id))
                let status = statuses[position]
                let provider = session.handoffTerminalID == nil ? session.provider.flatMap(Provider.init(rawValue:)) : nil
                let display = provider?.name
                let kind = provider?.kind.rawValue
                let reference = kind.map { AgentSessionRef(source: "flock", agent: $0, kind: "id", value: session.id) }
                result.tabs.append(.init(
                    id: tab, workspaceID: workspace, number: position + 1, label: session.name, paneCount: 1, agentStatus: status
                ))
                result.panes.append(.init(
                    id: pane, terminalID: terminal, workspaceID: workspace, tabID: tab, label: session.name,
                    cwd: session.directory, foregroundCWD: sessionFolders?[session.id], agent: kind, displayAgent: display,
                    agentStatus: status, agentSession: reference
                ))
                if let reference {
                    result.agents.append(.init(
                        id: pane, terminalID: terminal, workspaceID: workspace, tabID: tab, agent: kind,
                        displayAgent: display, name: session.name, status: status, session: reference, cwd: session.directory,
                        hasSent: session.hasSent
                    ))
                }
            }
        }
        return result
    }
}
