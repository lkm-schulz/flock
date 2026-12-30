import ActivityUI
import HerdrKit
import ShellKit
import SwiftUI
import ThemeKit

/// Icon-only label of a borderless button. The whole `size` square takes clicks; without the frame only the symbol does,
/// which leaves thin symbols such as `minus` nearly unclickable.
package struct IconButtonLabelStyle: LabelStyle {
    package static let size: CGFloat = 24
    /// Padding around the button that reduces its layout size to 16 pt, the height of a text line.
    package static let inlinePadding = (16 - size) / 2

    package func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .frame(minWidth: Self.size, minHeight: Self.size)
            .contentShape(.rect)
    }
}

extension LabelStyle where Self == IconButtonLabelStyle {
    package static var iconButton: Self { .init() }
}

extension View {
    /// Icon button in a line of text: the clickable square reaches past the 16 pt layout size, so the line keeps its
    /// height and spacing. Neighboring controls need 8 pt of spacing. The padding only works outside the button; inside
    /// the label it shrinks the clickable area too.
    package func inlineIconButton() -> some View {
        labelStyle(.iconButton).padding(IconButtonLabelStyle.inlinePadding)
    }
}

/// Text button in a notice bar. Clicks count up to `insets` around the text, where a plain borderless button takes them
/// on the text only; the layout size stays that of the text.
struct NoticeButton: View {
    /// Half the 8 pt spacing of the bar, so neighboring buttons do not overlap, and the vertical padding of the bar.
    static let insets = EdgeInsets(top: 10, leading: 4, bottom: 10, trailing: 4)

    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).padding(Self.insets).contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, -Self.insets.leading).padding(.vertical, -Self.insets.top)
    }
}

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
                .inlineIconButton().buttonStyle(.borderless).controlSize(.small)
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

/// SF Symbol and tint for a pane activity or an archived session. Colors stay muted except for panes waiting on the user.
package struct ActivityIcon: View {
    static let width: CGFloat = 18
    private let appearance: ActivityAppearance
    private let compact: Bool
    private let showsHelp: Bool
    @Environment(\.backgroundProminence) private var backgroundProminence

    /// - Parameters:
    ///   - activity: Nil for an archived session.
    ///   - showsHelp: Off where the enclosing control has a tooltip of its own.
    package init(activity: PaneActivity?, compact: Bool = false, showsHelp: Bool = true) {
        appearance = activity.map(ActivityAppearance.init) ?? .archived
        self.compact = compact
        self.showsHelp = showsHelp
    }

    package var body: some View {
        Image(systemName: appearance.symbol)
            // The tints are illegible on the selection color of a table.
            .foregroundStyle(backgroundProminence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: appearance.tint)))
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
        ForEach([PaneActivity.waitingOnUser, .working, .paused, .done, .idle, .shell, .unknown], id: \.self) { activity in
            Label { Text(ActivityIcon.label(activity)) } icon: { ActivityIcon(activity: activity) }
        }
    }
    .padding()
}
