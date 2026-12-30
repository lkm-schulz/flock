import SwiftUI

extension View {
    /// Fades scroll view content out above the bottom safe area bar and hides the content behind the bar.
    /// The soft scroll edge effect of macOS 26 fades only a short band, so text stays sharp behind a tall bar such
    /// as the prompt bar with the status line below it. Apply to the scroll view, before `safeAreaBar`.
    func bottomBarFade(length: CGFloat = 36) -> some View {
        modifier(BottomBarFade(length: length))
    }
}

private struct BottomBarFade: ViewModifier {
    let length: CGFloat
    /// Height of the bar, read from the bottom content inset the bar gives the scroll view.
    @State private var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.bottom } action: { _, inset in
                self.inset = inset
            }
            .mask {
                // Opaque down to just above the bar, then a gradient that ends inside the top of the bar, which is
                // glass, so the fade continues blurred behind it. The status line area stays clear.
                let overlap = min(length / 2, inset / 2)
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: inset > 0 ? length : 0)
                    Color.clear.frame(height: max(0, inset - overlap))
                }
                // The scroll view lays out between the toolbar and the bar and draws its content under both; the mask
                // spans all three, so the top scroll edge effect under the toolbar keeps content to blur.
                .ignoresSafeArea(edges: [.top, .bottom])
            }
    }
}
