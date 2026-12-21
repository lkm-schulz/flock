import SwiftUI

/// One line of state that takes the place of the prompt, or sits above it: why the chat accepts no input, or why it
/// shows no conversation.
struct ChatNotice: View {
    let symbol: String
    let title: String
    let message: String
    /// Button at the trailing end, such as "Try Again"; nil shows none.
    var action: Action?
    @Environment(\.chatTheme) private var theme

    /// A chat mirroring a pane another split of the window controls. A click in the split focuses it, which hands it
    /// control (`SplitLayout.controls`).
    static let viewOnly = ChatNotice(
        symbol: "eye", title: "View Only", message: "Another split controls this pane. Click here to type."
    )

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.tertiary)
            Text(title).foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
        .font(theme.caption)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        // The message can exceed one line; the tooltip shows it whole.
        .help(message)
        .accessibilityElement(children: action == nil ? .combine : .contain)
    }

    struct Action {
        let title: String
        let perform: () -> Void
    }
}
