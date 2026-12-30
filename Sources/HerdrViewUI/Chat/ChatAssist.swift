import SwiftUI

package struct InlineProgress: View {
    let label: LocalizedStringKey

    package init(_ label: LocalizedStringKey) {
        self.label = label
    }

    package var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(label)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ChatAssist: View {
    let title: LocalizedStringKey
    let loading: LocalizedStringKey
    let failure: String
    var draft: Binding<String>?
    let generate: (String) async throws -> String
    @Environment(\.dismiss) private var dismiss
    @State private var original = ""
    @State private var result: String?
    @State private var issue: String?
    @ScaledMetric private var width = NSFont.systemFontSize * 30

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                if result == nil && issue == nil {
                    InlineProgress(loading)
                } else {
                    Text(title).font(.headline)
                }
                Spacer()
                if draft == nil {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .keyboardShortcut(.cancelAction)
                        .help("Close")
                }
            }
            if let issue {
                Text(issue).foregroundStyle(.secondary)
            } else if let result {
                FittingScrollView(maxHeight: width) {
                    Text(result)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                if let draft, draft.wrappedValue != original {
                    Text("The draft changed. Close and try again.").foregroundStyle(.secondary)
                } else if draft != nil, result == original {
                    Text("No changes suggested").foregroundStyle(.secondary)
                }
            }
            if let draft {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let result {
                        Button("Replace Draft") {
                            guard draft.wrappedValue == original else { return }
                            draft.wrappedValue = result
                            dismiss()
                        }
                        .disabled(draft.wrappedValue != original || result == original)
                    }
                }
            }
        }
        .font(.body)
        .padding()
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            original = draft?.wrappedValue ?? ""
            do {
                result = try await generate(original)
            } catch {
                if !Task.isCancelled { issue = "\(failure): \(error.localizedDescription)" }
            }
        }
    }
}
