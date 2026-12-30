import SwiftUI

@MainActor @Observable
final class SessionTitleDraft: NSObject, NSPopoverDelegate {
    var name: String
    var notes: String
    var renameRequest: Int
    var saving = false
    private var originalName: String
    private var originalNotes: String

    init(name: String, notes: String, rename: Bool) {
        self.name = name
        self.notes = notes
        originalName = name
        originalNotes = notes
        renameRequest = rename ? 1 : 0
    }

    var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var changedName: String? { title == originalName ? nil : title }
    var changed: Bool { name != originalName || notes != originalNotes }
    var canDismiss: Bool { !saving && !changed }

    func refresh(name: String, notes: String) {
        if self.name == originalName { self.name = name }
        if self.notes == originalNotes { self.notes = notes }
        originalName = name
        originalNotes = notes
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool { canDismiss }
}

struct SessionTitleFields: View {
    @Bindable var draft: SessionTitleDraft
    let suggest: (() -> Void)?
    let suggesting: Bool
    let save: () -> Void
    let cancel: () -> Void
    @FocusState private var titleFocused: Bool
    @State private var selection: TextSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                TextField("Session name", text: $draft.name, selection: $selection, axis: .vertical)
                    .font(.headline)
                    .lineLimit(1...3)
                    .focused($titleFocused)
                    .onSubmit(save)
                    .task(id: draft.renameRequest) {
                        guard draft.renameRequest > 0 else { return }
                        titleFocused = true
                        selection = TextSelection(range: draft.name.startIndex ..< draft.name.endIndex)
                    }
                if let suggest {
                    Button("Suggest Title", systemImage: "sparkles", action: suggest)
                        .labelStyle(.iconOnly).help("Suggest a title from the latest request")
                        .controlSize(.small).disabled(suggesting)
                }
            }
            TextField("Add notes…", text: $draft.notes, axis: .vertical)
                .accessibilityLabel("Notes")
                .lineLimit(1...6)
                .foregroundStyle(.secondary)
            if draft.changed {
                HStack {
                    if draft.title.isEmpty { Text("Enter a session name").foregroundStyle(.secondary) }
                    Spacer()
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Button(draft.saving ? "Saving…" : "Save", action: save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.title.isEmpty)
                }
                .controlSize(.small)
            }
        }
        .textFieldStyle(.plain)
        .disabled(draft.saving)
    }
}
