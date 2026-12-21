import FlockKit
import SwiftUI

struct SessionTitle: View {
    let session: Catalog.Session
    let sessionStore: SessionCatalogStore
    let close: () -> Void
    @State private var name = ""
    @State private var notes = ""
    @State private var saving = false
    @State private var failure: String?

    private static let font = NSFont.preferredFont(forTextStyle: .body)
    private static let lineHeight = NSLayoutManager().defaultLineHeight(for: font)

    var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading) {
            TextField("Session name", text: $name)
                .textFieldStyle(.roundedBorder)
            Text("Notes").font(.headline)
            TextEditor(text: $notes)
                .accessibilityLabel("Notes")
                .font(.body)
                .frame(height: Self.lineHeight * 6)
            if title.isEmpty {
                Text("Enter a session name").foregroundStyle(.secondary)
            } else if let failure {
                Text("Couldn’t save session: \(failure)").foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") {
                    saving = true
                    failure = nil
                    Task {
                        defer { saving = false }
                        do {
                            try await sessionStore.execute(.editSession(id: session.id, name: title == session.name ? nil : title, notes: notes))
                            close()
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.isEmpty)
            }
        }
        .padding()
        .frame(width: Self.font.pointSize * 26)
        .onAppear {
            name = session.name
            notes = session.notes ?? ""
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving || name != session.name || notes != (session.notes ?? ""))
    }
}
