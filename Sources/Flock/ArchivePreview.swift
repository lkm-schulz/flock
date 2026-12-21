import AgentKit
import FlockKit
import ShellKit
import SwiftUI

struct ArchivePreview: View {
    struct Request: Identifiable {
        let hit: MessageHit
        let restored: @MainActor () -> Void
        var id: String { hit.sessionID }
    }

    let request: Request
    let sessionStore: SessionCatalogStore
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [ConversationItem]?
    @State private var issue: String?
    @State private var restoring = false

    var body: some View {
        VStack(alignment: .leading) {
            Text(request.hit.title).font(.headline).lineLimit(1)
            Text("\(request.hit.workspace) · \(request.hit.provider) · Archived")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            if let messages {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(messages) { item in
                                if let text = item.searchText {
                                    VStack(alignment: .leading) {
                                        Text(author(item)).font(.caption.bold()).foregroundStyle(.secondary)
                                        Text(highlight(text)).textSelection(.enabled)
                                    }
                                    .padding(.vertical)
                                    .id(item.id)
                                }
                            }
                        }
                    }
                    .onAppear { proxy.scrollTo(request.hit.itemID, anchor: .top) }
                }
            } else if issue == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            Divider()
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(restoring ? "Restoring…" : "Restore") {
                    restoring = true
                    Task {
                        defer { restoring = false }
                        do {
                            try await sessionStore.execute(.resume(request.hit.sessionID))
                            dismiss()
                            request.restored()
                        } catch {
                            issue = "Couldn’t restore chat: \(error.localizedDescription)"
                        }
                    }
                }
            }
            .disabled(restoring)
        }
        .interactiveDismissDisabled(restoring)
        .padding()
        .presentationSizing(.page)
        .task {
            do {
                let items = try await FlockClient().archivedMessages(request.hit.sessionID)
                if items.isEmpty { issue = "Couldn’t load chat: no indexed messages" }
                messages = items
            } catch {
                issue = "Couldn’t load chat: \(error.localizedDescription)"
            }
        }
    }

    private func author(_ item: ConversationItem) -> String {
        if case .userPrompt = item.content { return "You" }
        return request.hit.provider
    }

    private func highlight(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        if !request.hit.needle.isEmpty, let range = result.range(of: request.hit.needle, options: .caseInsensitive) {
            result[range].backgroundColor = Color.accentColor.opacity(0.2)
        }
        return result
    }
}
