import AgentKit
import Foundation
import ShellKit

/// One session in the session browser. Nil means unknown.
package struct RecentSession: Identifiable, Sendable, Equatable {
    package let id: String
    package let name: String
    package let notes: String?
    package let workspaceID: String
    package let workspace: String
    package let provider: Provider
    /// Open sessions are selected, archived ones resumed.
    package let isOpen: Bool
    /// Nil for an archived session.
    package let activity: PaneActivity?
    /// Nil for an open session.
    package let archivedAt: Date?
    /// Changes with a turn and with every other change that can change the facts.
    package let revision: Revision
    package let facts: SessionFacts
    /// Fields only the search reads.
    private let references: [String?]

    package struct Revision: Sendable, Hashable {
        let id: String
        let sessionID: String?
        /// Nil during a turn, so that requests within the turn don't count as changes.
        let status: String?
        let isOpen: Bool
        let model: String?
    }

    package var isWorking: Bool { revision.status == nil }

    init(_ session: Catalog.Session, in workspace: Catalog.Workspace, facts: SessionFacts?) {
        id = session.id
        name = session.name
        notes = session.notes
        workspaceID = workspace.id
        self.workspace = workspace.name
        provider = session.provider.flatMap(Provider.init) ?? .terminal
        isOpen = session.archived != true
        activity = isOpen ? session.activity : nil
        archivedAt = session.archived == true ? session.archivedAt : nil
        revision = Revision(id: session.id, sessionID: session.sessionID, status: isOpen && session.isWorking ? nil : session.status,
                            isOpen: isOpen, model: session.modelName)
        self.facts = facts ?? SessionFacts(started: session.startedAt, model: session.modelName)
        references = [session.sessionID, session.directory, workspace.directory]
    }

    /// Used share of the context window, 0 to 100 or above.
    package var contextPercentage: Double? {
        guard let tokens = facts.contextTokens, let window = facts.contextWindow, window > 0 else { return nil }
        return 100 * Double(tokens) / Double(window)
    }

    func matches(_ query: String) -> Bool {
        ([name, notes, workspace, provider.name, facts.model] + references).contains {
            $0?.localizedStandardContains(query) == true
        }
    }
}

/// Column order of the session browser. Unknown values come last in both directions.
package struct RecentOrder: SortComparator, Hashable, Sendable {
    package enum Column: Sendable { case name, agent, model, started, lastActive, archived, messages, context, size }

    package let column: Column
    package var order: SortOrder

    package init(_ column: Column, order: SortOrder = .reverse) {
        self.column = column
        self.order = order
    }

    package func compare(_ lhs: RecentSession, _ rhs: RecentSession) -> ComparisonResult {
        switch column {
        case .name: text(lhs.name, rhs.name)
        case .agent: text(lhs.provider.name, rhs.provider.name)
        case .model: text(lhs.facts.model, rhs.facts.model)
        case .started: value(lhs.facts.started, rhs.facts.started)
        case .lastActive: value(lhs.facts.lastActive, rhs.facts.lastActive)
        case .archived: value(lhs.archivedAt, rhs.archivedAt)
        case .messages: value(lhs.facts.messages, rhs.facts.messages)
        case .context: value(lhs.facts.contextTokens, rhs.facts.contextTokens)
        case .size: value(lhs.facts.bytes, rhs.facts.bytes)
        }
    }

    private func text(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        known(lhs, rhs) { $0.localizedStandardCompare($1) }
    }

    private func value<T: Comparable>(_ lhs: T?, _ rhs: T?) -> ComparisonResult {
        known(lhs, rhs) { $0 == $1 ? .orderedSame : $0 < $1 ? .orderedAscending : .orderedDescending }
    }

    private func known<T>(_ lhs: T?, _ rhs: T?, _ compare: (T, T) -> ComparisonResult) -> ComparisonResult {
        guard let lhs, let rhs else { return lhs == nil ? (rhs == nil ? .orderedSame : .orderedDescending) : .orderedAscending }
        let result = compare(lhs, rhs)
        guard order == .reverse else { return result }
        return switch result {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

/// Open or archived sessions under one heading of the session browser.
package struct RecentGroup: Identifiable, Sendable, Equatable {
    package let isOpen: Bool
    package let sessions: [RecentSession]
    package var id: Bool { isOpen }

    /// Open sessions before archived ones, each in the given order; a group without sessions is left out.
    package static func groups(_ sessions: [RecentSession]) -> [RecentGroup] {
        [true, false].compactMap { isOpen in
            let members = sessions.filter { $0.isOpen == isOpen }
            return members.isEmpty ? nil : RecentGroup(isOpen: isOpen, sessions: members)
        }
    }

    /// Table rows of the groups: nil for a heading.
    package static func rows(_ groups: [RecentGroup]) -> [RecentSession?] {
        groups.flatMap { [nil] + $0.sessions.map(Optional.some) }
    }
}

/// Filters and order of the session browser.
package struct RecentBrowser {
    /// Rolling days; a session with unknown last activity matches only `any`.
    package enum Period: Int, CaseIterable, Sendable {
        case any = 0, day = 1, week = 7, month = 30
    }

    package enum Model: Hashable, Sendable { case named(String), unknown }

    package var provider: Provider?
    package var model: Model?
    package var workspace: String?
    package var period = Period.any
    /// Nil shows open and archived sessions.
    package var isOpen: Bool?
    package var search = ""

    package init() {}

    /// A filter or a search is active.
    package var isFiltered: Bool {
        provider != nil || model != nil || workspace != nil || period != .any || isOpen != nil || !query.isEmpty
    }

    package var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Native Flock sessions, open and archived.
    package static func sessions(in catalog: Catalog, facts: [String: SessionFacts]) -> [RecentSession] {
        catalog.workspaces.filter(\.native).flatMap { workspace in
            workspace.sessions.filter(\.native).map { RecentSession($0, in: workspace, facts: facts[$0.id]) }
        }
    }

    /// `messageMatches` are the IDs of the sessions with a message that matches `query`.
    package func results(_ sessions: [RecentSession], messageMatches: Set<String>, order: [RecentOrder],
                         now: Date = Date()) -> [RecentSession] {
        let start = period == .any ? nil : now.addingTimeInterval(-Double(period.rawValue) * 86_400)
        let query = query
        return sessions.filter { session in
            guard provider == nil || provider == session.provider,
                  model == nil || model == session.facts.model.map(Model.named) ?? .unknown,
                  workspace == nil || workspace == session.workspaceID,
                  isOpen == nil || isOpen == session.isOpen else { return false }
            if let start {
                guard let last = session.facts.lastActive, last >= start else { return false }
            }
            return query.isEmpty || session.matches(query) || messageMatches.contains(session.id)
        }.sorted(using: order)
    }

    package func closedWorkspaces(in catalog: Catalog) -> [Catalog.Workspace] {
        let query = query
        return catalog.workspaces.filter { workspace in
            workspace.native && workspace.closed == true && (query.isEmpty
                || [workspace.name, workspace.directory].contains { $0?.localizedStandardContains(query) == true })
        }
    }
}
