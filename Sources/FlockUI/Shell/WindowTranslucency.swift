import AppKit
import SwiftUI
import ThemeKit

extension ThemeKit.Theme {
    /// Background of one detail split at `backgroundOpacity`: the palette background, or with system colors the window
    /// background. Nil where an opaque window already shows the right color (system colors at full opacity).
    /// Each region of a split has exactly one view painting this color, because a second translucent layer would
    /// raise the effective opacity.
    func splitBackground(dark: Bool) -> Color? {
        if usesSystemColors {
            return isTranslucent ? Color(nsColor: .windowBackgroundColor).opacity(backgroundOpacity) : nil
        }
        return Color(palette(dark: dark).background).opacity(backgroundOpacity)
    }
}

extension View {
    /// Makes the hosting main window translucent for a theme below full opacity: the window stops drawing its own
    /// background, and with `backgroundBlur` a behind-window blur fills the window. Content then paints its own
    /// translucent background (`Theme.splitBackground`).
    func windowTranslucency(_ theme: ThemeKit.Theme) -> some View {
        modifier(WindowTranslucency(translucent: theme.isTranslucent, blur: theme.backgroundBlur))
    }
}

private struct WindowTranslucency: ViewModifier {
    let translucent: Bool
    let blur: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if translucent && blur { BehindWindowBlur().ignoresSafeArea() }
            }
            .background(WindowOpacityConfigurator(translucent: translucent))
    }
}

/// Public-API behind-window blur. The blur radius is fixed by the system; only private CGS calls change it
/// (docs/design-rationale.md).
private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        // The sidebar material is the lightest tint that follows light and dark appearance; `.underWindowBackground`
        // rendered nearly opaque at 85% opacity.
        view.material = .sidebar
        // Stays blurred while the window is inactive; the inactive state would draw an opaque fill.
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Sets `isOpaque` and the background color of the hosting window. Opaque windows get the system defaults back.
private struct WindowOpacityConfigurator: NSViewRepresentable {
    let translucent: Bool

    func makeNSView(context: Context) -> ConfiguratorView { ConfiguratorView() }

    func updateNSView(_ view: ConfiguratorView, context: Context) {
        view.translucent = translucent
    }

    final class ConfiguratorView: NSView {
        var translucent = false {
            didSet { if translucent != oldValue { apply() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window else { return }
            window.isOpaque = !translucent
            window.backgroundColor = translucent ? .clear : .windowBackgroundColor
        }
    }
}
