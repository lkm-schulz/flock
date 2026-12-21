import Foundation
import HerdrKit
import ShellKit
import Testing

@Suite struct FileDraftStoreTests {
    private func store() -> FileDraftStore {
        FileDraftStore(url: FileManager.default.temporaryDirectory.appending(path: "drafts-\(UUID())/drafts.json"))
    }

    @Test func missingFileLoadsNoDrafts() throws {
        #expect(try store().load().isEmpty)
    }

    @Test func roundTripKeepsRecordsAndSkipsEmptyOnes() throws {
        let store = store()
        let records = [
            DraftRecord(pane: "w1:p1", terminal: "term_a", text: "fix the bug\nsecond line", attachments: [URL(filePath: "/tmp/a b.png")]),
            DraftRecord(pane: "w1:p2", terminal: nil, text: "", attachments: [URL(filePath: "/tmp/c.png")]),
        ]
        try store.save(records + [DraftRecord(pane: "w1:p3", terminal: "term_c", text: "")])
        #expect(try store.load() == records)
    }

    @Test func undecodableFileThrowsUnreadable() throws {
        let store = store()
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: store.url)
        #expect {
            try store.load()
        } throws: { error in
            if case .unreadable(path: store.url.path, reason: _) = error as? DraftStoreError { true } else { false }
        }
    }
}

@Suite struct DraftRestoreTests {
    private let always: (URL) -> Bool = { _ in true }

    @Test func dropsDraftsOfClosedPanes() {
        let records = [DraftRecord(pane: "w1:p1", terminal: "term_a", text: "kept"), DraftRecord(pane: "w1:p9", terminal: "term_z", text: "gone")]
        let assigned = DraftRestore.assign(records, to: ["w1:p1": "term_a"], fileExists: always)
        #expect(assigned.keys.sorted() == ["w1:p1"])
        #expect(assigned["w1:p1"]?.text == "kept")
    }

    @Test func followsTerminalToPaneMovedToAnotherWorkspace() {
        let records = [DraftRecord(pane: "w1:p1", terminal: "term_a", text: "moved")]
        let assigned = DraftRestore.assign(records, to: ["w2:p4": "term_a"], fileExists: always)
        #expect(assigned["w2:p4"] == DraftRecord(pane: "w2:p4", terminal: "term_a", text: "moved"))
    }

    @Test func keepsPaneIDAfterServerRestartIssuedNewTerminal() {
        let records = [DraftRecord(pane: "w1:p1", terminal: "term_old", text: "restarted")]
        let assigned = DraftRestore.assign(records, to: ["w1:p1": "term_new"], fileExists: always)
        #expect(assigned["w1:p1"] == DraftRecord(pane: "w1:p1", terminal: "term_new", text: "restarted"))
    }

    @Test func terminalMatchWinsOverPaneIDMatch() {
        let records = [
            DraftRecord(pane: "w1:p1", terminal: "term_gone", text: "by pane ID"),
            DraftRecord(pane: "w3:p2", terminal: "term_a", text: "by terminal"),
        ]
        let assigned = DraftRestore.assign(records, to: ["w1:p1": "term_a"], fileExists: always)
        #expect(assigned.count == 1)
        #expect(assigned["w1:p1"]?.text == "by terminal")
    }

    @Test func dropsMissingAttachmentsAndDraftsLeftEmpty() {
        let present = URL(filePath: "/tmp/present.png"), missing = URL(filePath: "/tmp/missing.png")
        let records = [
            DraftRecord(pane: "w1:p1", text: "text", attachments: [present, missing]),
            DraftRecord(pane: "w1:p2", text: "", attachments: [missing]),
        ]
        let assigned = DraftRestore.assign(records, to: ["w1:p1": "term_a", "w1:p2": "term_b"]) { $0 == present }
        #expect(assigned.keys.sorted() == ["w1:p1"])
        #expect(assigned["w1:p1"]?.attachments == [present])
    }
}
