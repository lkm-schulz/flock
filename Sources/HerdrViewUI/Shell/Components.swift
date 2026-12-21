import ActivityUI
import HerdrKit
import ShellKit
import SwiftUI
import ThemeKit

struct ErrorBanner: View {
    let model: WindowModel

    var body: some View {
        let errors = model.services.visibleErrors
        if !errors.isEmpty || model.commandError != nil {
            VStack(spacing: 6) {
                ForEach(errors, id: \.service) { error in
                    toast(Text("\(Text(error.service).bold())  \(error.message)")) {
                        model.services.dismissError(of: error.service)
                    }
                }
                if let message = model.commandError {
                    toast(Text(message)) { model.commandError = nil }
                }
            }
            .frame(maxWidth: CommandBarPanel.width)
            .padding(10)
        }
    }

    private func toast(_ message: Text, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            message.textSelection(.enabled)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
                .help("Dismiss")
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}

public extension Color {
    init(_ color: RGBAColor) {
        self.init(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
    }
}

/// SF Symbol and tint for a pane activity. Colors stay muted except for panes waiting on the user.
struct ActivityIcon: View {
    static let width: CGFloat = 18
    let activity: PaneActivity
    var compact = false
    /// Off where the enclosing control has a tooltip of its own.
    var showsHelp = true

    var body: some View {
        let appearance = ActivityAppearance(activity)
        Image(systemName: appearance.symbol)
            .foregroundStyle(Color(nsColor: appearance.tint))
            .imageScale(compact ? .small : .medium)
            .frame(width: Self.width)
            .help(showsHelp ? appearance.label : "")
            .accessibilityLabel(appearance.label)
    }

    static func label(_ activity: PaneActivity) -> String {
        ActivityAppearance(activity).label
    }
}

struct ShortcutNumber: View {
    let digit: Int

    var body: some View {
        Text(String(digit)).font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

struct ConnectionLabel: View {
    let state: HerdrConnectionState

    var body: some View {
        switch state {
        case .connecting:
            Label("Connecting to Herdr", systemImage: "circle.dotted").font(.caption).foregroundStyle(.secondary)
        case .live:
            EmptyView()
        case let .failed(reason):
            Label(reason, systemImage: "exclamationmark.triangle").font(.caption)
                .foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
        }
    }
}

#Preview("Activity icons") {
    VStack(alignment: .leading) {
        ForEach([PaneActivity.waitingOnUser, .working, .done, .idle, .shell, .unknown], id: \.self) { activity in
            Label { Text(ActivityIcon.label(activity)) } icon: { ActivityIcon(activity: activity) }
        }
    }
    .padding()
}
