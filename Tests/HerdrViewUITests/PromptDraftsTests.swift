import Foundation
import HerdrKit
@testable import HerdrViewUI
import ShellKit
import Testing
import TestSupport

@MainActor @Suite struct PromptDraftsTests {
    private let hour = Duration.seconds(3600)

    /// Polls until `condition` holds or `deadline` passes.
    private func eventually(within deadline: Duration = .seconds(3), _ condition: () -> Bool) async {
        let end = ContinuousClock.now + deadline
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func editsSaveOnceAfterThePause() async {
        let store = InMemoryDraftStore()
        let drafts = PromptDrafts(store: store, saveDelay: .milliseconds(50))
        drafts.load()
        drafts.sessionChanged(panes: ["w1:p1": "term_a"])
        // Without a suspension between the edits, a busy main actor cannot let a save run early.
        for text in ["h", "he", "hel", "hell", "hello"] { drafts["w1:p1"].text = text }
        #expect(store.saves.isEmpty)
        await eventually { !store.saves.isEmpty }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.saves == [[DraftRecord(pane: "w1:p1", terminal: "term_a", text: "hello")]])
    }

    @Test func flushSavesAtOnceAndSkipsUnchangedState() {
        let store = InMemoryDraftStore()
        let drafts = PromptDrafts(store: store, saveDelay: hour)
        drafts.load()
        drafts.sessionChanged(panes: ["w1:p1": "term_a"])
        drafts["w1:p1"].text = "draft"
        drafts.flush()
        drafts.flush()
        #expect(store.saves == [[DraftRecord(pane: "w1:p1", terminal: "term_a", text: "draft")]])
    }

    @Test func emptiedDraftIsRemovedFromStore() {
        let store = InMemoryDraftStore(records: [DraftRecord(pane: "w1:p1", terminal: "term_a", text: "old")])
        let drafts = PromptDrafts(store: store, saveDelay: hour)
        drafts.load()
        drafts.sessionChanged(panes: ["w1:p1": "term_a"])
        drafts["w1:p1"].text = ""
        drafts.flush()
        #expect(store.saves == [[]])
    }

    @Test func storedDraftsWaitForFirstSessionState() {
        let file = URL(filePath: "/tmp/pasted.png")
        let store = InMemoryDraftStore(records: [
            DraftRecord(pane: "w1:p1", terminal: "term_a", text: "kept", attachments: [file]),
            DraftRecord(pane: "w1:p2", terminal: "term_b", text: "closed pane"),
        ])
        let drafts = PromptDrafts(store: store, saveDelay: hour, fileExists: { _ in false })
        drafts.load()
        // A quit before Herdr answered writes the loaded drafts back untouched.
        drafts["w1:p3"].text = "typed early"
        drafts.flush()
        #expect(store.saves.last?.map(\.text) == ["kept", "closed pane", "typed early"])

        drafts.sessionChanged(panes: ["w1:p1": "term_a", "w1:p3": "term_c"])
        #expect(drafts["w1:p1"] == .init(text: "kept", attachments: []))
        drafts.flush()
        #expect(store.saves.last == [
            DraftRecord(pane: "w1:p1", terminal: "term_a", text: "kept"),
            DraftRecord(pane: "w1:p3", terminal: "term_c", text: "typed early"),
        ])
    }

    @Test func storeFailureIsReportedAndClearedBySuccess() {
        let store = InMemoryDraftStore()
        let drafts = PromptDrafts(store: store, saveDelay: hour)
        var reports: [DraftStoreError?] = []
        drafts.report = { reports.append($0) }
        drafts.sessionChanged(panes: ["w1:p1": "term_a"])
        store.fail(with: .io(path: "/x/drafts.json", reason: "disk full"))
        drafts["w1:p1"].text = "a"
        drafts.flush()
        store.fail(with: nil)
        drafts.flush()
        #expect(reports == [.io(path: "/x/drafts.json", reason: "disk full"), nil])
    }
}
