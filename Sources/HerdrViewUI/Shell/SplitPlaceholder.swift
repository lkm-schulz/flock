import SwiftUI

extension View {
    /// Placeholder of a whole split (`ContentUnavailableView`): fills the split and paints the split background.
    /// A placeholder hugs its content otherwise, and a background applied to it paints a rectangle around the text.
    /// Content under the placeholder stays visible through a translucent or absent split background, so callers hide
    /// content the placeholder replaces. `edges` as in `splitBackground(edges:)`.
    func splitPlaceholder(edges: Edge.Set = .all) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity).splitBackground(edges: edges)
    }

    /// Paints `Theme.splitBackground` behind the view and into the safe area at `edges`: under the toolbar, where the
    /// transcript scrolls, and under the status strip of a collapsed sidebar (`SplitDock`), which floats over the side
    /// margin of a chat. Each region of a split takes this background once: content of a terminal split leaves out
    /// `.leading`, because the split column paints the strip column beside the terminal (`SplitDock.inset`).
    func splitBackground(edges: Edge.Set = .all) -> some View {
        modifier(SplitBackground(edges: edges))
    }
}

private struct SplitBackground: ViewModifier {
    let edges: Edge.Set
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(services.theme.splitBackground(dark: colorScheme == .dark) ?? .clear, ignoresSafeAreaEdges: edges)
    }
}
