import FlockKit
import ShellKit
import SwiftUI
import UniformTypeIdentifiers

enum Edit: Identifiable {
    case workspace(directory: String?)
    case rename(String, String)

    var id: String {
        switch self {
        case .workspace: "New Workspace"
        case .rename: "Rename"
        }
    }
}

struct Editor: View {
    let edit: Edit
    let sessionStore: SessionCatalogStore
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var directory = "~/"
    @State private var workspaceName: String?
    @State private var lookup: (key: [String], id: String?)?
    @FocusState private var directoryFocused: Bool
    @State private var working = false
    @State private var error: String?
    @State private var browsing = false

    private var folder: URL { DirectoryCompletion().resolve(directory) }

    private var effectiveName: String {
        if case .workspace = edit {
            return workspaceName ?? (directory.isEmpty ? "" : folder.lastPathComponent)
        }
        return name
    }

    private var lookupKey: [String] {
        [directory] + sessionStore.catalog.workspaces.compactMap(\.directory)
    }

    private var existingID: String? { lookup?.key == lookupKey ? lookup?.id : nil }

    private var canSave: Bool {
        if case .workspace = edit {
            guard !directory.isEmpty, lookup?.key == lookupKey else { return false }
            if existingID != nil { return true }
        }
        return !effectiveName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(edit.id).font(.headline)
            Form {
                switch edit {
                case .workspace:
                    directoryField
                        .focused($directoryFocused)
                        .defaultFocus($directoryFocused, true)
                        .task(id: lookupKey) {
                            let key = lookupKey
                            let path = folder.path
                            let catalog = sessionStore.catalog
                            let index = await Task.detached {
                                try? catalog.workspaceIndex(for: path)
                            }.value
                            guard !Task.isCancelled else { return }
                            lookup = (key, index.map { catalog.workspaces[$0].id })
                        }
                    if existingID != nil {
                        Text("A workspace already exists for this folder.")
                            .foregroundStyle(.secondary)
                    } else {
                        LabeledContent("Name") {
                            WorkspaceNameField(name: Binding(get: { effectiveName }, set: { workspaceName = $0 }))
                                .overlay(alignment: .trailing) {
                                    if workspaceName != nil {
                                        Button { workspaceName = nil } label: {
                                            Image(systemName: "arrow.counterclockwise")
                                                .imageScale(.small)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                                .aspectRatio(1, contentMode: .fit)
                                                .contentShape(.rect)
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("Use folder name")
                                        .help("Use the folder name")
                                    }
                                }
                        }
                    }
                case .rename:
                    TextField("Name", text: $name)
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existingID != nil ? "Open workspace" : "Save") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding().frame(width: 460).disabled(working)
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.folder]) { result in
            do {
                directory = try result.get().path
            } catch { self.error = error.localizedDescription }
        }
        .onAppear {
            switch edit {
            case let .rename(_, value): name = value
            case let .workspace(path): if let path { directory = path }
            }
        }
    }

    private var directoryField: some View {
        LabeledContent("Directory") {
            DirectoryField(path: $directory) { browsing = true }
        }
    }

    private func save() {
        guard canSave else { return }
        let match = existingID
        let command: FlockCommand
        switch edit {
        case .workspace:
            if let match {
                command = .setClosed(workspace: match, closed: false)
            } else {
                command = .workspace(name: effectiveName, directory: folder.path)
            }
        case let .rename(id, _): command = .rename(id: id, name: name)
        }
        working = true
        Task {
            defer { working = false }
            do {
                let selected = try await sessionStore.execute(command)
                if let id = match ?? selected { select(id) }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct WorkspaceNameField: NSViewRepresentable {
    @Binding var name: String

    // Reserve a square inside the native bezel so long names scroll clear of the reset button.
    private final class Cell: NSTextFieldCell {
        override func drawingRect(forBounds rect: NSRect) -> NSRect {
            super.drawingRect(forBounds: rect.divided(atDistance: rect.height, from: .maxXEdge).remainder)
        }
    }

    final class Field: NSTextField {
        var name: Binding<String>?

        override func textDidChange(_ notification: Notification) {
            super.textDidChange(notification)
            name?.wrappedValue = stringValue
        }

        override class var cellClass: AnyClass? {
            get { Cell.self }
            set {}
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel("Name")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.name = $name
        field.isEnabled = context.environment.isEnabled
        if field.stringValue != name { field.stringValue = name }
    }
}
