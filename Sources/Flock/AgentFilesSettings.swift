import AppKit
import FlockKit
import SwiftUI

/// Files an agent reads in one project, grouped by the projects they apply to.
struct AgentFilesSettings: View {
    let provider: Provider
    let directory: String
    let writable: Bool
    /// `.instructions` or `.files`.
    let page: AgentPreferencesPage
    let revision: Int
    @State private var files: [AgentFile]?

    var body: some View {
        Form {
            if let files {
                if files.isEmpty { ContentUnavailableView("No Files", systemImage: "doc") }
                section("All Projects", files.filter { $0.scope == .user })
                section(projectName(directory), files.filter { $0.scope == .project })
                section("Set by Your Organization", files.filter { $0.scope == .managed })
            }
        }
        .formStyle(.grouped)
        .task(id: revision) {
            let result = page == .instructions
                ? await AgentFile.instructions(provider, directory: directory)
                : await AgentFile.configuration(provider, directory: directory)
            if !Task.isCancelled { files = result }
        }
    }

    @ViewBuilder private func section(_ title: String, _ files: [AgentFile]) -> some View {
        if !files.isEmpty {
            Section(title) {
                ForEach(files) { file in
                    LabeledContent {
                        FileMenu(url: file.url, editable: writable && file.scope != .managed && !file.isFolder)
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(file.title)
                                Text(abbreviated(file.isFolder ? file.url : file.url.deletingLastPathComponent()))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(file.url.path)
                            }
                        } icon: {
                            Image(systemName: file.isFolder ? "folder" : "doc.text").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

/// Actions of one configuration file.
struct FileMenu: View {
    let url: URL
    let editable: Bool
    @State private var problem: String?

    var body: some View {
        RowMenu {
            FileActions(url: url, editable: editable, problem: $problem)
        }
        .alert("Couldn’t open file", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
        } message: { Text(problem ?? "") }
    }
}

struct FileActions: View {
    let url: URL
    let editable: Bool
    @Binding var problem: String?

    var body: some View {
        if editable, let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            Button("Edit \(url.lastPathComponent)", systemImage: "pencil") {
                Task {
                    do {
                        _ = try await NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: .init())
                    } catch { problem = error.localizedDescription }
                }
            }
        }
        Button("Show \(url.lastPathComponent) in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

/// The "…" menu at the end of a settings row.
struct RowMenu<Actions: View>: View {
    @ViewBuilder let actions: Actions

    var body: some View {
        Menu("Actions", systemImage: "ellipsis.circle") { actions }
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
    }
}

func abbreviated(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

/// Name of the project in `directory`; the home directory stands for sessions outside any project.
func projectName(_ directory: String) -> String {
    directory == URL.homeDirectory.path ? "Home Folder" : URL(filePath: directory).lastPathComponent
}
