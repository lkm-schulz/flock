import AgentKit
import SwiftUI

struct RewindPicker: View {
    let items: [ConversationItem]
    let messageID: String?
    let projectDirectory: String?
    let fileSession: (any AgentSession)?
    let choose: (ConversationItem, FileRewindPreview?) -> Void
    @State private var selection: String?

    var body: some View {
        let prompts = items.reversed().filter { if case .userPrompt = $0.content { true } else { false } }
        let selectedID = messageID ?? selection ?? prompts.first?.id
        let selected = prompts.first { $0.id == selectedID }
        VStack(alignment: .leading, spacing: 12) {
            if messageID != nil {
                Text("Rewind to this message?").font(.headline)
                if let selected {
                    RewindMessage(item: selected)
                } else {
                    Text("This message is no longer available.").foregroundStyle(.secondary)
                }
            } else {
                Label("Rewind Conversation", systemImage: "clock.arrow.circlepath").font(.title3.bold())
                if prompts.isEmpty {
                    ContentUnavailableView("No messages to rewind to", systemImage: "bubble.left")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    List(prompts, selection: Binding { selectedID } set: { selection = $0 }) { item in
                        RewindMessage(item: item)
                            .padding(.vertical, 6)
                    }
                    .listStyle(.inset)
                    .frame(height: min(260, 20 + 40 * CGFloat(prompts.count)))
                }
            }
            if selected != nil {
                Text("This message returns to the editor. All later messages are removed.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            RewindActions(session: fileSession, projectDirectory: projectDirectory, target: selected?.id, latest: prompts.first?.id) { preview in
                if let selected { choose(selected, preview) }
            }
            .id([selected?.id, prompts.first?.id, fileSession?.id.value])
        }
        .padding(20)
        // No `presentationSizing`: with `.fitted` the sheet keeps its opening height, and content that grows overflows.
        .frame(width: messageID == nil ? 560 : 400)
    }
}

private struct RewindMessage: View {
    let item: ConversationItem

    var body: some View {
        if case let .userPrompt(prompt) = item.content {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(prompt.text.isEmpty ? "Attachment" : prompt.text)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(prompt.text)
                if let timestamp = item.timestamp {
                    Text(timestamp, format: Calendar.current.isDateInToday(timestamp)
                        ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .help(timestamp.formatted())
                }
            }
        }
    }
}

private struct RewindActions: View {
    let session: (any AgentSession)?
    let projectDirectory: String?
    let target: String?
    let latest: String?
    let choose: (FileRewindPreview?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preview: FileRewindPreview?
    @State private var failure: String?
    @State private var restoreFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session != nil, target != nil {
                if let preview, !preview.files.isEmpty {
                    GroupBox {
                        VStack(alignment: .leading) {
                            Toggle(isOn: $restoreFiles) {
                                Text(preview.files.count == 1 ? "Also restore 1 file" : "Also restore \(preview.files.count) files")
                                    .fontWeight(.medium)
                            }
                            RewindFiles(files: preview.files, projectDirectory: projectDirectory)
                            if restoreFiles {
                                Text("Later edits may be overwritten and new files deleted. Shell commands aren’t undone.")
                                    .font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(6)
                    }
                } else if let failure {
                    Text("File restore unavailable: \(failure)").font(.callout).foregroundStyle(.secondary)
                } else if preview != nil {
                    Text("No file changes to restore.").foregroundStyle(.secondary)
                } else {
                    InlineProgress("Checking file changes…").foregroundStyle(.secondary)
                }
            } else if target != nil {
                Text("Files stay unchanged.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(restoreFiles ? "Rewind and Restore Files" : "Rewind", role: .destructive) {
                    choose(restoreFiles ? preview : nil)
                }
                .disabled(target == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .task {
            guard let session, let target, let latest else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                preview = try await session.fileRewindPreview(beforePrompt: target, lastSeenPromptID: latest)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct RewindFiles: View {
    let files: [String]
    let projectDirectory: String?

    nonisolated static func displayPath(_ path: String, in directory: String?) -> String {
        guard let directory, directory.hasPrefix("/") else { return path }
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        guard path.hasPrefix(prefix) else { return path }
        let relative = path.dropFirst(prefix.count)
        guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else { return path }
        return String(relative)
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
        .frame(maxHeight: 100)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        VStack(alignment: .leading) {
            ForEach(files, id: \.self) { path in
                Label {
                    Text(verbatim: Self.displayPath(path, in: projectDirectory))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "doc")
                }
                .help(path)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
