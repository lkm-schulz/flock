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
        var value: Session

        init(_ value: Session) { self.value = value }
    }

    package private(set) var workspaces: [Workspace] = []
    private var sessions: [String: Cell] = [:]

    package init() {}

    package func session(_ id: String) -> Session? { sessions[id]?.value }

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
                if let cell = sessions[session.id] {
                    if cell.value != value { cell.value = value }
                } else {
                    sessions[session.id] = Cell(value)
                }
            }
        }
        for id in sessions.keys where !active.contains(id) { sessions[id] = nil }
    }
}
