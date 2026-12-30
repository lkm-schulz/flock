import HerdrKit
@testable import HerdrViewUI
import Testing

@MainActor struct SidebarPreviewTests {
    @Test func switchesImmediatelyAndIgnoresLateDismissal() {
        let previews = SidebarPreviews()
        previews.hover("a", inside: true)
        #expect(previews.visible == nil)
        previews.finish(.show("a"))
        previews.hover("a", inside: false)
        previews.hover("b", inside: true)
        #expect(previews.visible == "b")
        previews.finish(.hide("a"))
        previews.dismiss("a")
        #expect(previews.visible == "b")
        previews.hover("b", inside: false)
        previews.finish(.hide("b"))
        previews.hover("c", inside: true)
        #expect(previews.visible == nil)
        #expect(previews.pending == .show("c"))
    }

    @Test func menuCancelsPendingAndVisiblePreviews() {
        let previews = SidebarPreviews()
        previews.hover("a", inside: true)
        previews.menuOpened()
        previews.finish(.show("a"))
        previews.hover("b", inside: true)
        #expect(previews.visible == nil)
        #expect(previews.pending == nil)
        previews.menuClosed()
        previews.hover("b", inside: true)
        previews.finish(.show("b"))
        previews.menuOpened()
        #expect(previews.visible == nil)
        previews.pin("a")
        #expect(previews.visible == nil)
        previews.menuClosed()
        previews.hover("b", inside: true)
        #expect(previews.visible == "a")
    }

    @Test func enteringPreviewCancelsDismissal() {
        let previews = SidebarPreviews()
        previews.hover("a", inside: true)
        previews.finish(.show("a"))
        previews.hover("a", inside: false)
        previews.hover("a", inside: true)
        previews.finish(.hide("a"))
        #expect(previews.visible == "a")
    }
}
