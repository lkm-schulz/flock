import FlockKit
import SwiftUI

struct Discovery: View {
    let sessionStore: SessionCatalogStore
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sources: Catalog?
    @State private var preview: Catalog.Session?
    @State private var issue: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Herdr and Terminals").font(.headline)
                Spacer()
                if preview != nil { Button("Back") { preview = nil } }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            if let preview {
                Terminal(session: preview)
            } else if let sources {
                if !sources.unavailable.isEmpty {
                    Text("Offline: " + sources.unavailable.joined(separator: ", ")).foregroundStyle(.secondary)
                }
                List(sources.workspaces) { workspace in
                    Section(workspace.name) {
                        ForEach(workspace.sessions) { session in
                            HStack {
                                Text(session.name)
                                Spacer()
                                Button("Attach") { preview = session }
                                if session.legacy {
                                    Menu(session.provider == nil ? "New Terminal in Same Directory" : "Save to Library") {
                                        ForEach(sessionStore.catalog.openWorkspaces) { space in
                                            Button(space.name) { save(session, in: space.id) }
                                        }
                                    }.fixedSize().disabled(sessionStore.catalog.openWorkspaces.isEmpty || busy)
                                }
                            }
                        }
                    }
                }
                if sessionStore.catalog.openWorkspaces.isEmpty {
                    Text("Create a Flock workspace to save a session.").foregroundStyle(.secondary)
                }
            } else if issue == nil { ProgressView() }
        }
        .padding().frame(width: 620, height: 440)
        .task {
            do { sources = try await FlockClient().perform(.discover).catalog }
            catch { issue = error.localizedDescription }
        }
    }

    private func save(_ session: Catalog.Session, in workspace: String) {
        busy = true
        Task {
            defer { busy = false }
            do {
                if let id = try await sessionStore.execute(.importLegacy(session: session, workspace: workspace)) {
                    if session.provider == nil { select(id); dismiss() }
                    else { issue = "Saved to Library. Exit the original agent in Herdr before resuming." }
                }
            } catch { issue = error.localizedDescription }
        }
    }
}
