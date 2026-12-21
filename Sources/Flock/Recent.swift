import FlockKit
import SwiftUI

struct Recent: View {
    let sessionStore: SessionCatalogStore
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var pending: String?
    @State private var issue: String?

    private struct Entry: Identifiable {
        let workspace: Catalog.Workspace
        let session: Catalog.Session?
        var id: String { session?.id ?? workspace.id }
        var name: String { session?.name ?? workspace.name }
        var detail: String {
            guard let session else { return workspace.directory ?? "" }
            let provider = session.provider.flatMap(Provider.init(rawValue:)) ?? .terminal
            return "\(workspace.name) · \(provider.name)"
        }

        func matches(_ query: String) -> Bool {
            let fields = [name, detail, id, session?.notes, session?.provider, session?.sessionID, session?.terminalID]
            return query.isEmpty || fields.contains { $0?.localizedStandardContains(query) == true }
        }
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let spaces = sessionStore.catalog.workspaces.filter(\.native)
        let sessions = sessionStore.catalog.archivedSessions.map {
            Entry(workspace: $0.workspace, session: $0.session)
        }.filter { $0.matches(query) }
        let closed = spaces.filter { $0.closed == true }.map { Entry(workspace: $0, session: nil) }
            .filter { $0.matches(query) }

        VStack(alignment: .leading) {
            HStack {
                Text("Recent").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("Search sessions, notes, and workspaces", text: $search)
                .textFieldStyle(.roundedBorder)
            List {
                if !sessions.isEmpty {
                    Section("Archived sessions") { ForEach(sessions) { row($0) } }
                }
                if !closed.isEmpty {
                    Section("Closed workspaces") { ForEach(closed) { row($0) } }
                }
            }
            .overlay {
                if sessions.isEmpty && closed.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No recent items", systemImage: "clock",
                            description: Text("Archived sessions and closed workspaces appear here."))
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            if let issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
        }
        .disabled(pending != nil)
        .padding()
        .presentationSizing(.page)
    }

    private func row(_ entry: Entry) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(entry.name).lineLimit(1).help(entry.name)
                Text(entry.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let notes = entry.session?.notes, !notes.isEmpty {
                    Text(notes).lineLimit(2).font(.callout)
                }
            }
            Spacer()
            if pending == entry.id {
                ProgressView().controlSize(.small)
            } else {
                Button(entry.session == nil ? "Reopen" : "Resume") { restore(entry) }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func restore(_ entry: Entry) {
        guard pending == nil else { return }
        pending = entry.id
        issue = nil
        Task {
            defer { pending = nil }
            do {
                if let session = entry.session {
                    try await sessionStore.execute(.resume(session.id))
                    select(session.id)
                } else {
                    try await sessionStore.execute(.setClosed(workspace: entry.workspace.id, closed: false))
                }
                dismiss()
            } catch {
                issue = entry.session == nil
                    ? "Couldn’t reopen workspace: \(error.localizedDescription)"
                    : "Couldn’t resume session: \(error.localizedDescription)"
            }
        }
    }
}
