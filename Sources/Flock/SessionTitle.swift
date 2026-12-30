import FlockKit
import HerdrViewUI
import SwiftUI

struct SessionTitle: View {
    let session: Catalog.Session
    let sessionStore: SessionCatalogStore
    let draft: SessionTitleDraft
    let details: @MainActor () -> SessionFolderInfo?
    let close: () -> Void
    @State private var failure: String?
    @State private var suggesting = false
    @State private var suggestionIssue: String?
    @AppStorage(LocalGeneration.Key.titles, store: LocalGeneration.preferences) private var policy = LocalGeneration.automatic

    private func save() {
        guard !draft.saving, draft.changed, !draft.title.isEmpty else { return }
        let command = FlockCommand.editSession(id: session.id, name: draft.changedName, notes: draft.notes)
        draft.saving = true
        failure = nil
        Task {
            defer { draft.saving = false }
            do {
                try await sessionStore.execute(command)
                close()
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    var body: some View {
        let current = sessionStore.catalog.session(session.id) ?? session
        let suggestion: (() -> Void)? = current.provider != nil && policy != .off ? { suggesting = true } : nil
        VStack(alignment: .leading, spacing: 12) {
            SessionTitleFields(draft: draft, suggest: suggestion, suggesting: suggesting, save: save, cancel: close)
            if suggesting { InlineProgress("Suggesting a title…").font(.subheadline).foregroundStyle(.secondary) }
            if let suggestionIssue { Text(suggestionIssue).foregroundStyle(.secondary) }
            if let failure {
                Text("Couldn’t save session: \(failure)").foregroundStyle(.red).textSelection(.enabled)
            }
            if let role = current.agentRole {
                LabeledContent("Agent Role", value: role)
                if current.status == "disconnected" {
                    Button("Reconnect with Default Role") {
                        Task { await sessionStore.apply(.reconnectWithDefaultRole(session: current.id, role: role)) }
                    }
                    .disabled(!draft.canDismiss)
                }
            }
            if let info = details() {
                SessionOverview(info: info, sessionID: current.sessionID,
                                resumeCommand: current.handoffTerminalID == nil ? current.resumeCommand : nil) {
                    if draft.canDismiss { close() }
                }
            }
        }
        .padding(16)
        .frame(width: 412, alignment: .leading)
        .onChange(of: [current.name, current.notes ?? ""]) {
            draft.refresh(name: current.name, notes: current.notes ?? "")
        }
        .task(id: suggesting) {
            guard suggesting else { return }
            let original = draft.name
            suggestionIssue = nil
            defer { suggesting = false }
            do {
                guard policy.allowed else { suggestionIssue = "Paused in Low Power Mode"; return }
                let result = try await FlockClient().perform(.activity(session: session.id, scope: .preview, generate: false))
                guard let preview = result.activity?.preview, preview.request != nil else {
                    suggestionIssue = "Send a message before requesting a title"
                    return
                }
                let title = try await SessionTitleGenerator.suggestion(for: preview)
                guard !Task.isCancelled, original == draft.name, !draft.saving else { return }
                if let title { draft.name = title }
                else { suggestionIssue = "Couldn’t suggest a title: no response from Apple Intelligence" }
            } catch {
                if !Task.isCancelled, original == draft.name, !draft.saving { suggestionIssue = error.localizedDescription }
            }
        }
    }
}
