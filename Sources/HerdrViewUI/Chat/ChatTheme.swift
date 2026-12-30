import SwiftUI
import ThemeKit

/// Colors and fonts of the chat, resolved from the app theme for one color scheme.
/// With `usesSystemColors` the chat uses system colors and ignores the palettes.
struct ChatTheme {
    var style: MarkdownStyle
    /// Nil: the window background shows through. Carries the theme background opacity.
    var background: Color?
    var foreground: Color
    var accent: Color
    /// Text color of inline code in rendered Markdown; nil: the text color.
    var inlineCode: Color?
    /// Prompts and closing messages as glass speech bubbles (`PreferenceKey.chatBubbles`).
    var bubbles = true

    init(_ theme: ThemeKit.Theme, scheme: ColorScheme, bubbles: Bool = true) {
        self.bubbles = bubbles
        style = MarkdownStyle(theme: theme)
        background = theme.splitBackground(dark: scheme == .dark)
        if theme.usesSystemColors {
            foreground = .primary
            accent = .accentColor
        } else {
            let palette = scheme == .dark ? theme.dark : theme.light
            foreground = Color(palette.foreground)
            accent = Color(palette.accent)
        }
        inlineCode = theme.colorInlineCode ? Color(theme.inlineCode.color(dark: scheme == .dark)) : nil
    }

    /// Small transcript text: captions, tool rows, fold rows. Controls around the transcript use system fonts.
    var caption: Font { style.body(scaledBy: Self.captionScale) }
    static let captionScale = 0.86
    var captionCode: Font { style.code(scaledBy: Self.captionCodeScale) }
    static let captionCodeScale = 0.92
}

private struct ChatThemeKey: EnvironmentKey {
    static let defaultValue = ChatTheme(.default, scheme: .light)
}

extension EnvironmentValues {
    var chatTheme: ChatTheme {
        get { self[ChatThemeKey.self] }
        set { self[ChatThemeKey.self] = newValue }
    }
}

@MainActor enum PromptMotion {
    static let bubble = Animation.spring(duration: 0.22, bounce: 0.22)
    static let duration = 0.36
    static let spring = Spring(duration: duration, bounce: 0.38)
    static let send = Animation.interpolatingSpring(spring)
    static let shrink: CGFloat = 0.05
    static let returnLift: CGFloat = -5

    struct Entrance: ViewModifier {
        let distance: CGFloat

        func body(content: Content) -> some View {
            content
                .scaleEffect(1 - distance * shrink, anchor: .bottomTrailing)
                .opacity(1 - distance)
        }
    }

    static let transition = AnyTransition.modifier(active: Entrance(distance: 1), identity: Entrance(distance: 0))

    // SwiftUI measures initial velocity in remaining distances per second.
    static func remainder(after elapsed: TimeInterval) -> (distance: Double, velocity: Double)? {
        guard elapsed < duration else { return nil }
        let distance = 1 - spring.value(target: 1.0, time: elapsed)
        guard abs(distance) > 0.001 else { return nil }
        return (distance, spring.velocity(target: 1.0, time: elapsed) / distance)
    }
}
