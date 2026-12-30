import AgentKit
import FlockKit
import HerdrViewUI
import SwiftUI

enum ActivityPage: Hashable, Identifiable {
    case inbox, digest, catchUp(String)

    var id: Self { self }
}

struct ActivityButton: View {
    let scene: FlockScene
    @Environment(AppServices.self) private var services
    @AppStorage(LocalGeneration.Key.inbox) private var inbox = true
    @AppStorage(LocalGeneration.Key.digest, store: LocalGeneration.preferences) private var digest = LocalGeneration.automatic

    private var hasPendingInput: Bool {
        guard inbox else { return false }
        let pending = Set(services.pendingRequests.values.joined().map { $0.session.value })
        return scene.sessionStore.catalog.openWorkspaces.contains { workspace in
            workspace.openSessions.contains { $0.isInboxItem(hasRequest: pending.contains($0.id)) }
        }
    }

    var body: some View {
        if inbox || digest != .off {
            let pending = hasPendingInput
            Button("Activity", systemImage: "tray.full") {
                scene.activityPage = inbox ? .inbox : .digest
            }
            .overlay(alignment: .topTrailing) {
                if pending {
                    Circle().fill(.orange).frame(width: 6, height: 6)
                        .allowsHitTesting(false)
                }
            }
            .help(pending ? "Activity: Pending input" : "Activity")
            .accessibilityValue(pending ? "Pending input" : "")
        }
    }
}

private extension Catalog.Session {
    func isInboxItem(hasRequest: Bool) -> Bool {
        provider != nil && (status == "blocked" || hasRequest)
    }
}

struct CatchUpButton: View {
    let scene: FlockScene
    let id: String
    @AppStorage(LocalGeneration.Key.catchUp, store: LocalGeneration.preferences) private var policy = LocalGeneration.automatic

    var body: some View {
        if policy != .off {
            Button("Catch Me Up", systemImage: "clock.arrow.circlepath") { scene.activityPage = .catchUp(id) }
        }
    }
}

struct SessionActivityView: View {
    let scene: FlockScene
    @State var page: ActivityPage
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @AppStorage(LocalGeneration.Key.inbox) private var inbox = true
    @AppStorage(LocalGeneration.Key.digest, store: LocalGeneration.preferences) private var digest = LocalGeneration.automatic
    @AppStorage(LocalGeneration.Key.catchUp, store: LocalGeneration.preferences) private var catchUp = LocalGeneration.automatic
    @State private var workspace: String?

    private var catalog: Catalog { scene.sessionStore.catalog }

    @Namespace private var activityFocus

    var body: some View {
        ScrollView {
            if case .catchUp(let id) = page {
                if let session = catalog.session(id), session.archived != true {
                    VStack(alignment: .leading) {
                        header(session)
                        ActivityDetail(id: id, scope: .catchUp, policy: catchUp).id(session.status)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                } else {
                    ContentUnavailableView("Session unavailable", systemImage: "bubble.left")
                }
            } else {
                sessions
            }
        }
        .id(page)
        .id(workspace)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaBar(edge: .top, spacing: 0) {
            GlassEffectContainer {
                HStack {
                    HStack {
                        if page == .inbox || page == .digest { workspaceMenu }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    title
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .keyboardShortcut(.cancelAction)
                        .help("Close")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .controlSize(.large)
            .padding()
        }
        .focusScope(activityFocus)
        .presentationSizing(.page)
        .onChange(of: catalog.openWorkspaces.map(\.id)) { _, ids in
            if let workspace, !ids.contains(workspace) { self.workspace = nil }
        }
    }

    @ViewBuilder private var title: some View {
        if case .catchUp = page {
            heading("Catch Me Up")
        } else if inbox && digest != .off {
            Picker("Activity", selection: $page) {
                Text("Inbox").tag(ActivityPage.inbox)
                Text("Digest").tag(ActivityPage.digest)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .tint(.secondary)
            .fixedSize()
            .glassEffect(.regular, in: .capsule)
        } else {
            heading(inbox ? "Attention Inbox" : "Workspace Digest")
        }
    }

    private func heading(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.headline)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
    }

    private var workspaceMenu: some View {
        let name = catalog.openWorkspaces.first { $0.id == workspace }?.name ?? "All Workspaces"
        return Menu {
            Picker("Workspace", selection: $workspace) {
                Text("All Workspaces").tag(String?.none)
                ForEach(catalog.openWorkspaces) { space in Text(space.name).tag(Optional(space.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.button)
        .buttonStyle(.glass)
        .help(name)
    }

    @ViewBuilder private var sessions: some View {
        let requests = Dictionary(grouping: services.pendingRequests.values.joined(), by: { $0.session.value })
        let groups = catalog.openWorkspaces.compactMap { space -> (Catalog.Workspace, [Catalog.Session])? in
            guard workspace == nil || workspace == space.id else { return nil }
            let rows = space.openSessions.filter {
                page == .digest ? $0.provider != nil : $0.isInboxItem(hasRequest: requests[$0.id] != nil)
            }
            return rows.isEmpty ? nil : (space, rows)
        }
        if groups.isEmpty {
            ContentUnavailableView(page == .inbox ? "No pending requests" : "No agent sessions",
                                   systemImage: page == .inbox ? "tray" : "bubble.left.and.bubble.right")
                .containerRelativeFrame(.vertical)
        } else {
            LazyVStack(alignment: .leading) {
                ForEach(groups, id: \.0.id) { space, rows in
                    if workspace == nil {
                        Label(space.name, systemImage: "folder").font(.title3.bold())
                            .lineLimit(1).help(space.name).padding(.top)
                    }
                    ForEach(rows) { session in
                        row(session, requests: requests[session.id] ?? [])
                    }
                }
            }
            .padding([.horizontal, .bottom])
        }
    }

    private func row(_ session: Catalog.Session, requests: [AgentRequest]) -> some View {
        GroupBox {
            VStack(alignment: .leading) {
                header(session)
                if requests.isEmpty && session.status == "blocked" {
                    question("Waiting for your input", blocking: true)
                }
                ForEach(requests) { request in
                    question(request.activityLabel, blocking: request.blocksTurn)
                }
                if page == .digest {
                    ActivityDetail(id: session.id, scope: .digest, policy: digest)
                        .id(session.status)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private func question(_ text: String, blocking: Bool) -> some View {
        Label {
            Text(text).fontWeight(.medium).lineLimit(3)
        } icon: {
            Image(systemName: blocking ? "exclamationmark.bubble.fill" : "questionmark.bubble")
                .foregroundStyle(blocking ? Color.orange : Color.secondary)
        }
        .help(blocking ? "Waiting for your input" : "Optional question")
    }

    private func header(_ session: Catalog.Session) -> some View {
        HStack {
            Text(session.name).font(.headline).lineLimit(1).help(session.name)
            if let provider = session.provider.flatMap(Provider.init) {
                Text(provider.name).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open", systemImage: "arrow.up.right") {
                scene.pending = session.id
                dismiss()
            }
            .controlSize(.small)
            .prefersDefaultFocus(in: activityFocus)
            .accessibilityLabel("Open \(session.name)")
            .help("Open \(session.name)")
        }
    }
}
