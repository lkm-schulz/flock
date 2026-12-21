import Foundation
import HerdrKit
@testable import HerdrViewUI
import Testing

struct ArchiveConfirmationTests {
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
