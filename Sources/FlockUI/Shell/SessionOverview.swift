import HerdrKit
import ShellKit
import SwiftUI

package struct SessionFolderInfo: Equatable {
    let pane: PaneID
    let path: String
    let project: String
    let branch: String?
    let recent: [String]

    let workspace: String
    let worktree: String?
    let agent: String?
    let version: String?
    let model: String?
    let effort: String?

    var location: String {
        [workspace, worktree].compactMap { $0 }.joined(separator: "  ›  ")
    }
}

package struct SessionOverview: View {
    private let info: SessionFolderInfo
    private let sessionID: String?
    private let resumeCommand: String?
    private let close: () -> Void

    package init(info: SessionFolderInfo, sessionID: String?, resumeCommand: String?, close: @escaping () -> Void) {
        self.info = info
        self.sessionID = sessionID
        self.resumeCommand = resumeCommand
        self.close = close
    }

    @State private var expanded = false
    @State private var checkouts: [SessionFolders.Checkout] = []
    @State private var errorText: String?
    @State private var activityUnavailable = false
    @State private var opening = false

    package var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let agent = info.agent {
                Divider()
                cli(agent)
            }
            Divider()
            HStack {
                Label("Session Folder", systemImage: "folder").font(.headline).fixedSize()
                Spacer()
                if let branch = info.branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .foregroundStyle(.secondary).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            checkout(path: info.path, branch: nil)
            HStack {
                Button("Show in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: info.path, directoryHint: .isDirectory)])
                    close()
                }
                Button("Open in Terminal", systemImage: "apple.terminal") {
                    opening = true
                    Task {
                        defer { opening = false }
                        do {
                            try await TerminalOpener.open(directory: info.path)
                            close()
                        } catch { errorText = error.localizedDescription }
                    }
                }
                .disabled(opening)
                Spacer()
                Button("Copy Path", systemImage: "doc.on.doc") {
                    copy(info.path)
                    close()
                }
                .labelStyle(.iconOnly)
                .help("Copy path")
            }
            .controlSize(.small)
            if let errorText {
                Text(errorText).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if activityUnavailable {
                Text("Couldn’t load recent worktrees").foregroundStyle(.secondary)
            }
            if !checkouts.isEmpty {
                Divider()
                DisclosureGroup(isExpanded: $expanded) {
                    ViewThatFits(in: .vertical) {
                        rows.fixedSize(horizontal: false, vertical: true)
                        ScrollView { rows }
                    }
                    .frame(maxHeight: 180)
                    .fixedSize(horizontal: false, vertical: true)
                } label: {
                    HStack {
                        Text("Recent Activity").font(.headline)
                        Spacer()
                        Text(checkouts.count == 1 ? "1 worktree" : "\(checkouts.count) worktrees")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
            }
        }
        .task(id: info) {
            checkouts = []
            activityUnavailable = false
            do {
                let recent = try await SessionFolders.recent(directories: info.recent, excluding: info.path)
                if !Task.isCancelled { checkouts = recent }
            } catch {
                if !Task.isCancelled { activityUnavailable = info.branch != nil || !FileManager.default.fileExists(atPath: info.path) }
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func cli(_ agent: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(agent, systemImage: "apple.terminal").font(.headline)
                if let version = info.version { Text(verbatim: version).foregroundStyle(.secondary) }
            }
            if let model = info.model {
                HStack {
                    Text("Model").foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: [model, info.effort].compactMap { $0 }.joined(separator: "  ·  "))
                        .multilineTextAlignment(.trailing)
                }
            }
            if let sessionID {
                HStack {
                    Text("Session ID").foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 4)
                    Text(verbatim: sessionID).font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(sessionID)
                    Button("Copy Session ID", systemImage: "doc.on.doc") { copy(sessionID) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy session ID")
                }
            }
            if let resumeCommand {
                Button("Copy Resume Command", systemImage: "terminal") { copy(resumeCommand) }
                    .controlSize(.small)
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(checkouts, id: \.path) { row in
                checkout(path: row.path, branch: row.branch)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func checkout(path: String, branch: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: SessionFolders.displayPath(path, relativeTo: info.project))
                .font(.system(.body, design: .monospaced))
                .help(path)
            if let branch {
                Label(branch, systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}
