import FlockKit
import SwiftUI

struct ClaudeFolderConsent: View {
    let folder: ClaudeFolder
    let session: String
    let store: SessionCatalogStore
    /// Whether the split takes the keyboard.
    let focused: Bool
    @State private var busy = false

    var body: some View {
        ContentUnavailableView {
            Label("Trust This Folder for Claude Code?", systemImage: "lock.shield")
        } description: {
            VStack(spacing: 12) {
                Text(verbatim: folder.path)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .foregroundStyle(.primary)
                Text("Project hooks and MCP servers can run commands as your user when Claude Code starts. Only trust folders from sources you know.")
                Text("Flock will start all open Claude Code sessions in this folder and remember your choice.")
            }
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack { actions }
            }
            .disabled(busy)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Archive Session") { perform(.archive(session)) }
        Button("Trust Folder") { perform(.trustClaudeFolder(session: session, folder: folder)) }
            // Only the focused split has a default button: Return in another split must not trust the folder.
            .keyboardShortcut(focused ? .defaultAction : nil)
    }

    private func perform(_ command: FlockCommand) {
        busy = true
        Task {
            defer { busy = false }
            await store.apply(command)
        }
    }
}
