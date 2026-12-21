import Foundation
import ShellKit

package struct MenuActivity: Sendable, Equatable {
    package static var preferences: UserDefaults { UserDefaults(suiteName: FlockIPC.service + ".menu")! }
    package static let visibilityKey = "showInMenuBar"
    package static let displayKey = "sessionDisplay"

    package enum Display: String, Sendable { case activityOnly, byWorkspace }

    package struct Group: Sendable, Equatable {
        package let heading: String?
        package let entries: [Entry]
    }

    package struct Entry: Sendable, Equatable {
        package let workspace: String
        package let name: String
        package let id: String
        package let activity: PaneActivity
    }

    private var workspaces: [Group] = []

    package func groups(for display: Display) -> [Group] {
        switch display {
        case .activityOnly:
            [waiting, working, done].filter { !$0.isEmpty }.map { Group(heading: nil, entries: $0) }
        case .byWorkspace:
            workspaces
        }
    }

    package let error: String?
    package private(set) var waiting: [Entry] = []
    package private(set) var working: [Entry] = []
    package private(set) var done: [Entry] = []
    package var activeCount: Int { waiting.count + working.count }

    package enum Indicator: Sendable { case idle, working, waiting, done }

    package var indicator: Indicator {
        if error != nil || !waiting.isEmpty { return .waiting }
        if !done.isEmpty { return .done }
        return working.isEmpty ? .idle : .working
    }

    package init(_ catalog: Catalog, error: String? = nil) {
        self.error = error
        for workspace in catalog.openWorkspaces {
            let entries = workspace.openSessions.map { session in
                Entry(workspace: workspace.name, name: session.name, id: session.id,
                      activity: session.provider == nil ? .shell : PaneActivity(status: session.agentStatus))
            }
            workspaces.append(Group(heading: workspace.name, entries: entries))
            for entry in entries {
                switch entry.activity {
                case .waitingOnUser: waiting.append(entry)
                case .working: working.append(entry)
                case .done: done.append(entry)
                case .idle, .shell, .unknown: break
                }
            }
        }
    }
}
