import FlockKit
import SwiftUI

/// Requests of the session browser that only read.
struct RecentSource: Sendable {
    /// Facts of one session, or of every session for nil.
    var facts: @Sendable (String?) async throws -> SessionFactsReport
    /// IDs of the sessions with a message that matches the query.
    var messageMatches: @Sendable (String) async throws -> Set<String>
    var lastExchange: @Sendable (String) async throws -> SessionPreview?

    static let service = RecentSource(
        facts: { try await FlockClient().sessionFacts($0) },
        messageMatches: { query in
            // The service returns at most one hit per session, so the number of sessions bounds the reply.
            Set(try await FlockClient().searchMessages(query, workspace: nil, limit: .max).map(\.sessionID))
        },
        lastExchange: { try await FlockClient().lastExchange($0) }
    )
}

/// Session browser: open and archived sessions, and closed workspaces.
struct Recent: View {
    private enum Scope { case sessions, workspaces }
    private struct FactsRequest: Equatable {
        let sessions: [RecentSession.Revision]
        let attempt: Int
    }

    let sessionStore: SessionCatalogStore
    var source = RecentSource.service
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope = Scope.sessions
    @State private var browser = RecentBrowser()
    @State private var order = [RecentOrder(.lastActive)]
    @State private var selection: String?
    @State private var previewed: String?
    @State private var facts = [String: SessionFacts]()
    @State private var factsIssue: String?
    @State private var isLoading = false
    @State private var attempt = 0
    @State private var messageMatches = Set<String>()
    @State private var searchIssue: String?
    @State private var pending: String?
    @State private var issue: String?

    var body: some View {
        let catalog = sessionStore.catalog
        let sessions = RecentBrowser.sessions(in: catalog, facts: facts)
        let results = browser.results(sessions, messageMatches: messageMatches, order: order)
        VStack(spacing: 0) {
            header
            switch scope {
            case .sessions:
                filters(sessions, matches: results.count)
                Divider()
                if results.isEmpty {
                    noSessions(isEmpty: sessions.isEmpty).frame(maxHeight: .infinity)
                } else {
                    RecentTable(sessions: results, selection: $selection, order: $order, previewed: $previewed, source: source,
                                update: { facts.merge($0.facts) { $1 } }, open: open)
                }
            case .workspaces:
                Divider()
                closedWorkspaces(browser.closedWorkspaces(in: catalog))
            }
            issues
            if scope == .sessions {
                Divider()
                actions(results.first { $0.id == selection })
            }
        }
        .disabled(pending != nil)
        .frame(minWidth: 1040, idealWidth: 1080, maxWidth: .infinity, minHeight: 420, idealHeight: 640, maxHeight: .infinity)
        .presentationSizing(.fitted)
        .task(id: FactsRequest(sessions: sessions.map(\.revision), attempt: attempt)) { await loadFacts() }
        // The preview of a row the filters hide must not open once the row returns.
        .onChange(of: results.contains { $0.id == previewed }) { _, isListed in if !isListed { previewed = nil } }
        .task(id: browser.query) { await searchMessages() }
    }

    private var header: some View {
        HStack {
            Text("Library").font(.headline)
            Picker("Show", selection: $scope) {
                Text("Sessions").tag(Scope.sessions)
                Text("Closed Workspaces").tag(Scope.workspaces)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            TextField("Search", text: $browser.search,
                      prompt: Text(scope == .sessions ? "Search names, notes, and messages" : "Search names and folders"))
                .textFieldStyle(.roundedBorder)
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding()
    }

    private func filters(_ sessions: [RecentSession], matches: Int) -> some View {
        HStack {
            Picker("Agent", selection: $browser.provider) {
                Text("Agent: All").tag(Provider?.none)
                ForEach(Provider.allCases.filter { provider in sessions.contains { $0.provider == provider } }, id: \.self) {
                    Text($0.name).tag(Optional($0))
                }
            }
            Picker("Model", selection: $browser.model) {
                Text("Model: All").tag(RecentBrowser.Model?.none)
                ForEach(Set(sessions.compactMap(\.facts.model)).sorted(using: .localizedStandard), id: \.self) {
                    Text($0).tag(Optional(RecentBrowser.Model.named($0)))
                }
                if sessions.contains(where: { $0.facts.model == nil }) {
                    Text("Unknown").tag(Optional(RecentBrowser.Model.unknown))
                }
            }
            Picker("Workspace", selection: $browser.workspace) {
                Text("Workspace: All").tag(String?.none)
                ForEach(workspaces(sessions)) { Text($0.label).tag(Optional($0.id)) }
            }
            Picker("Last Active", selection: $browser.period) {
                Text("Last active: Any time").tag(RecentBrowser.Period.any)
                Text("Last 24 hours").tag(RecentBrowser.Period.day)
                Text("Last 7 days").tag(RecentBrowser.Period.week)
                Text("Last 30 days").tag(RecentBrowser.Period.month)
            }
            Picker("Status", selection: $browser.isOpen) {
                Text("Status: All").tag(Bool?.none)
                Text("Open").tag(Optional(true))
                Text("Archived").tag(Optional(false))
            }
            Spacer()
            if browser.isFiltered { clearFilters.buttonStyle(.link) }
            if isLoading { ProgressView().controlSize(.small) }
            Text("\(matches) of \(sessions.count)")
                .foregroundStyle(.secondary).monospacedDigit().fixedSize()
                .accessibilityLabel("\(matches) of \(sessions.count) sessions")
        }
        .labelsHidden()
        .lineLimit(1)
        .controlSize(.small)
        .padding([.horizontal, .bottom])
    }

    private struct WorkspaceOption: Identifiable {
        let id: String
        let label: String
    }

    /// Workspaces with sessions; the folder tells apart workspaces of the same name.
    private func workspaces(_ sessions: [RecentSession]) -> [WorkspaceOption] {
        let used = Set(sessions.map(\.workspaceID))
        let spaces = sessionStore.catalog.workspaces.filter { used.contains($0.id) }
        let names = Dictionary(grouping: spaces, by: \.name)
        return spaces.map { space in
            let isUnique = names[space.name]?.count == 1
            return WorkspaceOption(id: space.id, label: isUnique ? space.name : "\(space.name) · \(space.directory ?? space.id)")
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    @ViewBuilder private func noSessions(isEmpty: Bool) -> some View {
        if isEmpty {
            ContentUnavailableView("No Sessions", systemImage: "archivebox", description: Text("Open and archived sessions appear here."))
        } else {
            ContentUnavailableView {
                Label("No sessions match", systemImage: "line.3.horizontal.decrease")
            } description: {
                Text(activeFilters)
            } actions: {
                clearFilters
            }
        }
    }

    private var clearFilters: some View {
        Button("Clear Filters") { browser = RecentBrowser() }
    }

    private var activeFilters: String {
        var parts = [String]()
        if let provider = browser.provider { parts.append(provider.name) }
        switch browser.model {
        case .named(let name): parts.append(name)
        case .unknown: parts.append("unknown model")
        case nil: break
        }
        if let id = browser.workspace, let space = sessionStore.catalog.workspaces.first(where: { $0.id == id }) { parts.append(space.name) }
        switch browser.period {
        case .any: break
        case .day: parts.append("last 24 hours")
        case .week: parts.append("last 7 days")
        case .month: parts.append("last 30 days")
        }
        if let isOpen = browser.isOpen { parts.append(isOpen ? "open" : "archived") }
        if !browser.query.isEmpty { parts.append("“\(browser.query)”") }
        return parts.joined(separator: ", ")
    }

    private func closedWorkspaces(_ workspaces: [Catalog.Workspace]) -> some View {
        List(workspaces) { workspace in
            HStack {
                VStack(alignment: .leading) {
                    Text(workspace.name).lineLimit(1)
                    if let directory = workspace.directory {
                        Text(directory).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(directory)
                    }
                }
                Spacer()
                if pending == workspace.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Reopen") { reopen(workspace) }.accessibilityLabel("Reopen \(workspace.name)")
                }
            }
        }
        .overlay {
            if workspaces.isEmpty {
                if browser.query.isEmpty {
                    ContentUnavailableView("No Closed Workspaces", systemImage: "folder", description: Text("Workspaces you close appear here."))
                } else {
                    ContentUnavailableView.search(text: browser.query)
                }
            }
        }
    }

    @ViewBuilder private var issues: some View {
        if issue != nil || (scope == .sessions && (factsIssue != nil || searchIssue != nil)) {
            VStack(alignment: .leading) {
                if scope == .sessions, let factsIssue {
                    HStack(alignment: .firstTextBaseline) {
                        Text(factsIssue).foregroundStyle(.secondary)
                        Button("Retry") { attempt += 1 }.buttonStyle(.link).disabled(isLoading)
                    }
                }
                if scope == .sessions, let searchIssue { Text(searchIssue).foregroundStyle(.secondary) }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private func actions(_ selected: RecentSession?) -> some View {
        HStack {
            Text(selected?.isOpen == true ? "Return to show, Space or force click to preview"
                                          : "Return to resume, Space or force click to preview")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            if pending != nil { ProgressView().controlSize(.small) }
            Button("Preview") { previewed = selected?.id }.disabled(selected == nil)
            Button(selected?.actionTitle ?? "Resume") { if let selected { open(selected) } }
                .keyboardShortcut(.defaultAction).disabled(selected == nil)
        }
        .help(selected == nil ? "Select a session" : "")
        .padding()
    }

    private func loadFacts() async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let report = try await source.facts(nil)
            guard !Task.isCancelled else { return }
            facts = report.facts
            factsIssue = report.issue
        } catch {
            if !Task.isCancelled { factsIssue = "Couldn’t load session details: \(error.localizedDescription)" }
        }
    }

    private func searchMessages() async {
        let query = browser.query
        messageMatches = []
        searchIssue = nil
        guard !query.isEmpty else { return }
        do {
            // One request per pause in typing.
            try await Task.sleep(for: .milliseconds(150))
            let matches = try await source.messageMatches(query)
            if !Task.isCancelled { messageMatches = matches }
        } catch {
            if !Task.isCancelled { searchIssue = "Couldn’t search messages: \(error.localizedDescription)" }
        }
    }

    private func open(_ session: RecentSession) {
        previewed = nil
        if session.isOpen {
            select(session.id)
            dismiss()
        } else {
            run(session.id, failure: "Couldn’t resume session") {
                try await sessionStore.execute(.resume(session.id))
                select(session.id)
                dismiss()
            }
        }
    }

    private func reopen(_ workspace: Catalog.Workspace) {
        run(workspace.id, failure: "Couldn’t reopen workspace") {
            try await sessionStore.execute(.setClosed(workspace: workspace.id, closed: false))
            dismiss()
        }
    }

    private func run(_ id: String, failure: String, _ action: @escaping () async throws -> Void) {
        guard pending == nil else { return }
        pending = id
        issue = nil
        Task {
            defer { pending = nil }
            do { try await action() }
            catch { issue = "\(failure): \(error.localizedDescription)" }
        }
    }
}
