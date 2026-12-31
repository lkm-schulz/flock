import Observation

/// Menu readers observe workspace metadata and a single session, independently of other catalog changes.
@MainActor @Observable
package final class SessionMenus {
    package struct Workspace: Identifiable, Equatable {
        package let id: String
        package let name: String
        package let directory: String?
        package let open: Bool
    }

    package struct Session: Equatable {
        package let id: String
        package let workspace: String
        package let provider: String?
        package let status: String
        package let hasSent: Bool?
        package let sessionID: String?
        package let handedOff: Bool
        package let canHandoff: Bool
        package let resumeCommand: String?
    }

    @Observable fileprivate final class Cell {
        var value: Session?
    }

    package private(set) var workspaces: [Workspace] = []
    @ObservationIgnored private var sessions: [String: Cell] = [:]

    package init() {}

    private func cell(_ id: String) -> Cell {
        if let cell = sessions[id] { return cell }
        let cell = Cell()
        sessions[id] = cell
        return cell
    }

    package func session(_ id: String) -> Session? { cell(id).value }

    package func update(_ catalog: Catalog) {
        let spaces = catalog.workspaces.map {
            Workspace(id: $0.id, name: $0.name, directory: $0.directory, open: $0.native && $0.closed != true)
        }
        if spaces != workspaces { workspaces = spaces }
        var active = Set<String>()
        for space in catalog.openWorkspaces {
            for session in space.openSessions {
                active.insert(session.id)
                let value = Session(
                    id: session.id, workspace: space.id, provider: session.provider, status: session.status,
                    hasSent: session.hasSent, sessionID: session.sessionID, handedOff: session.handoffTerminalID != nil,
                    canHandoff: session.canHandoff, resumeCommand: session.resumeCommand
                )
                let current = cell(session.id)
                if current.value != value { current.value = value }
            }
        }
        for (id, cell) in sessions where !active.contains(id) && cell.value != nil { cell.value = nil }
    }
}
