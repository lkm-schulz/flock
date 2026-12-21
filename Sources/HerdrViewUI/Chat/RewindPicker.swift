import AgentKit
import SwiftUI

struct RewindPicker: View {
    let items: [ConversationItem]
    let choose: (ConversationItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?

    var body: some View {
        let prompts = items.reversed().filter { if case .userPrompt = $0.content { true } else { false } }
        VStack(alignment: .leading) {
            Text("Rewind Conversation").font(.headline)
            if prompts.isEmpty {
                ContentUnavailableView("No prompts to rewind to", systemImage: "clock.arrow.circlepath")
            } else {
                List(prompts, selection: $selection) { item in
                    if case let .userPrompt(prompt) = item.content {
                        VStack(alignment: .leading) {
                            Text(prompt.text.isEmpty ? "Attachment" : prompt.text).lineLimit(3)
                            if let timestamp = item.timestamp {
                                Text(timestamp, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Text("Rewinding removes the selected prompt and all later messages. Files stay unchanged.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rewind", role: .destructive) {
                    if let item = prompts.first(where: { $0.id == selection }) { choose(item) }
                }
                .disabled(selection == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .presentationSizing(.page)
    }
}
