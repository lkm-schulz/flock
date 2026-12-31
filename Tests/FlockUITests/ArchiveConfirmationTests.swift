import Foundation
import Observation
import Synchronization
import HerdrKit
@testable import FlockUI
import Testing
import TestSupport

struct ArchiveConfirmationTests {
    @MainActor @Test func menuActionsIgnoreStatusAndFollowOrder() throws {
        let model = WindowModel.restoredForTests()
        let store = try #require(model.services.session as? FakeHerdrSessionStore)
        let panes = store.snapshot.panes.map(\.id)
        let first = try #require(panes.first)
        let workspace = try #require(store.snapshot.orderedWorkspaces.first?.id)
        _ = model.sidebarSelection.select(Set(panes))
        let changed = Mutex(false)
        withObservationTracking {
            _ = model.closeTargets(clicked: first)
            _ = model.plannedMove(.workspace(workspace), by: 1)
        } onChange: {
            changed.withLock { $0 = true }
        }
        store.snapshot.panes[0].agentStatus = .working
        #expect(!changed.withLock { $0 })
        store.snapshot.panes.removeFirst()
        #expect(changed.withLock { $0 })
        #expect(model.closeTargets(clicked: first) == panes.dropFirst().map(HerdrTarget.pane))
    }

    @MainActor @Test func archiveShortcutUsesSidebarSelectionInOrder() throws {
        let model = WindowModel.restoredForTests()
        let focused = try #require(model.focusedTarget(.pane))
        let panes = Fixtures.snapshot.panes.map(\.id)
        #expect(model.archiveTargets == [focused])
        _ = model.sidebarSelection.select(Set(panes))
        #expect(model.archiveTargets == panes.map(HerdrTarget.pane))
        #expect(model.closePaneTargets == [focused])

        _ = model.sidebarSelection.select([PaneID(rawValue: "gone"), PaneID(rawValue: "also-gone")])
        #expect(model.archiveTargets.isEmpty)
    }

    @Test func archiveMotionTracksSingleAndBatchRemovals() {
        let before = Fixtures.snapshot
        let motion = ArchiveMotion(previous: before)
        var after = before
        let first = after.panes.removeFirst()
        #expect(motion.removals(in: after, reduceMotion: false) == [first.id])
        #expect(motion.removals(in: after, reduceMotion: true).isEmpty)
        after.panes.removeAll()
        #expect(motion.removals(in: after, reduceMotion: false) == Set(before.panes.map(\.id)))
        #expect(motion.removals(in: after, reduceMotion: true).isEmpty)
        #expect(motion.removals(in: before, reduceMotion: false).isEmpty)
        #expect(motion.removals(in: .empty, reduceMotion: false).isEmpty)
    }

    @MainActor @Test func archiveClearsOnlyTheOriginalSelectionOnSuccess() async throws {
        let model = WindowModel.restoredForTests()
        let panes = ["a", "b"].map { PaneID(rawValue: $0) }
        let replacement = Set(["c", "d"].map { PaneID(rawValue: $0) })
        _ = model.sidebarSelection.select(Set(panes))
        await #expect(throws: ShellCommandError.self) {
            try await model.archiveSelection(panes) { _ in throw ShellCommandError("Session busy") }
        }
        #expect(model.sidebarSelection.panes == Set(panes))
        try await model.archiveSelection(panes) { batch in
            #expect(batch == panes)
            #expect(model.sidebarSelection.panes == Set(panes))
            _ = model.sidebarSelection.select(replacement)
        }
        #expect(model.sidebarSelection.panes == replacement)
        try await model.archiveSelection(Array(replacement)) { _ in }
        #expect(!model.sidebarSelection.isMultiple)
    }

    @Test func onlySessionArchivesCanSkipConfirmation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = HerdrTarget.pane(PaneID(rawValue: "Flock/1"))
        let other = HerdrTarget.pane(PaneID(rawValue: "Flock/2"))
        let tab = HerdrTarget.tab(TabID(rawValue: "Flock/1"))
        let workspace = HerdrTarget.workspace(WorkspaceID(rawValue: "Flock/w"))
        func prompts(_ targets: [HerdrTarget], native: Bool = true) -> Bool {
            HerdrTarget.requiresConfirmation(targets, nativeSessions: native, defaults: defaults)
        }

        #expect(prompts([session]))
        #expect(prompts([session, other]))
        defaults.set("NO", forKey: PreferenceKey.confirmArchive)
        #expect(!prompts([session]))
        defaults.set(false, forKey: PreferenceKey.confirmArchive)
        #expect(!prompts([session]))
        #expect(!prompts([session, other]))
        #expect(!prompts([tab]))
        #expect(prompts([workspace]))
        #expect(prompts([workspace, session]))
        #expect(prompts([session], native: false))
        #expect(prompts([tab], native: false))
        defaults.set(true, forKey: PreferenceKey.confirmArchive)
        #expect(prompts([session]))
    }
}
