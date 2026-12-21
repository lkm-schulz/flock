import AgentKit
import ClaudeKit
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import TestSupport

extension WindowModel {
    /// Window as `RootView` leaves it after appearing, on fake services: sidebar collapsed to docks, restored, first
    /// pane filled in.
    @MainActor static func restoredForTests() -> WindowModel {
        let store = FakeHerdrSessionStore()
        let services = AppServices(
            session: store, commands: FakeHerdrCommands(), agents: AgentRegistry([ClaudeIntegration.fake(store: store)]),
            keymaps: FakeKeymapSource(), terminals: FakeTerminalFeedFactory(), themes: InMemoryThemeStore(theme: .system),
            statuslines: InMemoryStatuslineStore(), markdown: PlainTextRenderer(), channel: .dev
        )
        let model = WindowModel(services: services)
        model.restoreSidebar(.dock)
        model.isRestored = true
        model.fillEmptyWindow()
        return model
    }
}
