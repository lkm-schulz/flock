@testable import FlockKit
import Observation
import Synchronization
import Testing

@MainActor @Suite struct SessionMenusTests {
    private let menus = SessionMenus()

    private func catalog() -> Catalog {
        var catalog = Catalog()
        let sessions = ["Flock/1", "Flock/2"].map {
            Catalog.Session(id: $0, name: $0, directory: "/project", provider: "codex", sessionID: "original", terminalID: "", status: "idle")
        }
        catalog.workspaces = [
            .init(id: "Flock/a", name: "A", sessions: sessions),
            .init(id: "Flock/b", name: "B", sessions: []),
        ]
        return catalog
    }

    private func notifiesReader(_ catalog: Catalog) -> Bool {
        let notified = Mutex(false)
        withObservationTracking {
            _ = menus.session("Flock/1")
            _ = menus.workspaces
        } onChange: {
            notified.withLock { $0 = true }
        }
        menus.update(catalog)
        return notified.withLock { $0 }
    }

    @Test func onlyMenuChangesNotify() {
        var catalog = catalog()
        menus.update(catalog)
        #expect(!notifiesReader(catalog))
        catalog.workspaces[0].sessions[1].status = "working"
        catalog.workspaces[0].sessions[0].notes = "updated"
        #expect(!notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.canHandoff == true)
        catalog.workspaces[0].sessions[0].status = "working"
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.canHandoff == false)
        catalog.workspaces[0].sessions[0].sessionID = "resumed"
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.resumeCommand?.contains("resumed") == true)
        catalog.workspaces[0].sessions[0].handoffTerminalID = "terminal"
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.handedOff == true)
    }

    @Test func membershipIsObservedPerSession() {
        var catalog = catalog()
        menus.update(catalog)
        let other = catalog.workspaces[0].sessions.removeLast()
        catalog.workspaces[1].sessions.append(other)
        menus.update(catalog)
        catalog.workspaces[1].sessions.removeAll()
        #expect(!notifiesReader(catalog))
        catalog.workspaces[1].sessions.append(other)
        #expect(!notifiesReader(catalog))
        let first = catalog.workspaces[0].sessions.removeFirst()
        #expect(notifiesReader(catalog))
        #expect(menus.session(first.id) == nil)
        catalog.workspaces[0].sessions.append(first)
        #expect(notifiesReader(catalog))
        #expect(menus.session(first.id)?.id == first.id)
    }

    @Test func moveArchiveAndRestore() {
        var catalog = catalog()
        menus.update(catalog)
        let session = catalog.workspaces[0].sessions.removeFirst()
        catalog.workspaces[1].sessions.append(session)
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.workspace == "Flock/b")
        catalog.workspaces[1].sessions[0].archived = true
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1") == nil)
        catalog.workspaces[1].sessions[0].archived = false
        #expect(notifiesReader(catalog))
        #expect(menus.session("Flock/1")?.sessionID == "original")
        catalog.workspaces[0].closed = true
        #expect(notifiesReader(catalog))
        #expect(menus.workspaces.filter(\.open).map(\.id) == ["Flock/b"])
        #expect(menus.session("Flock/2") == nil)
    }
}
