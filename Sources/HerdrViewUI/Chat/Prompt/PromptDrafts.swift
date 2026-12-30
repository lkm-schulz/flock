import Foundation
import HerdrKit
import Observation
import ShellKit

/// Unsent prompt of each pane, kept while the pane is not shown and across app launches.
/// A pane shown in two splits or windows shares one draft, as Claude Code has one input per pane.
/// Observation is per pane: editing one draft updates only the views of that pane, not every kept chat view.
///
/// Persistence (with a `store`):
/// - `load()` reads the stored drafts; the drafts wait until the first session state (`sessionChanged`) assigns them
///   to panes (`DraftRestore`), so no draft is dropped before the app knows which panes exist.
/// - Every change saves after `saveDelay` without further changes; `flush()` saves at once (app termination).
/// - A save stores the non-empty drafts of panes in the latest session state, each with the terminal of its pane.
///   Before the first session state, a save keeps the loaded drafts. A save equal to the last one writes nothing.
/// - Failures go to `report`; a later success reports `nil`.
@MainActor
final class PromptDrafts {
    struct Draft: Equatable {
        var text = ""
        var attachments: [URL] = []

        var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
    }

    var report: (DraftStoreError?) -> Void = { _ in }

    var attachmentsChanged: ((Set<URL>, Set<URL>) -> Void)?

    /// Include pending restoration, edits not yet flushed, and the last on-disk draft during a failed save.
    func protectedAttachments() throws -> Set<String> {
        var urls = slots.values.flatMap { $0.draft.attachments }
        urls += pending?.flatMap(\.attachments) ?? []
        urls += try store?.load().flatMap(\.attachments) ?? []
        return Set(urls.map { $0.resolvingSymlinksInPath().lastPathComponent })
    }

    private var slots: [PaneID: DraftSlot] = [:]
    private let store: (any DraftStore)?
    private let saveDelay: Duration
    private let fileExists: (URL) -> Bool
    /// Drafts read by `load()`, until the first session state assigns them.
    private var pending: [DraftRecord]?
    /// Terminal of each pane in the latest session state; nil before the first.
    private var panes: [PaneID: TerminalID]?
    private var lastSaved: [DraftRecord]?
    private var saveTask: Task<Void, Never>?

    init(
        store: (any DraftStore)? = nil, saveDelay: Duration = .seconds(2),
        fileExists: @escaping (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) {
        self.store = store
        self.saveDelay = saveDelay
        self.fileExists = fileExists
    }

    subscript(pane: PaneID) -> Draft {
        get { slot(pane).draft }
        set {
            let slot = slot(pane)
            guard slot.draft != newValue else { return }
            if slot.draft.attachments != newValue.attachments {
                attachmentsChanged?(Set(slot.draft.attachments), Set(newValue.attachments))
            }
            slot.draft = newValue
            scheduleSave()
        }
    }

    /// Puts a message back into an empty prompt field. False when the pane holds another draft, or when the stored
    /// drafts are not assigned yet.
    func putBack(_ text: String, _ attachments: [URL], in pane: PaneID) -> Bool {
        guard pending == nil, self[pane].isEmpty else { return false }
        self[pane] = Draft(text: text, attachments: attachments)
        return true
    }

    func load() {
        guard let store else { return }
        do {
            let records = try store.load()
            pending = records
            lastSaved = records
            report(nil)
        } catch {
            report(error)
        }
    }

    /// Latest session state: every pane with its terminal. Callers pass only state loaded from Herdr, never the empty
    /// state before the first snapshot, which would drop every stored draft.
    func sessionChanged(panes: [PaneID: TerminalID]) {
        self.panes = panes
        guard let records = pending else { return }
        pending = nil
        for (pane, record) in DraftRestore.assign(records, to: panes, fileExists: fileExists) where slot(pane).draft.isEmpty {
            slot(pane).draft = Draft(text: record.text, attachments: record.attachments)
        }
        scheduleSave()
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        save()
    }

    /// Records a save writes now, ordered by pane.
    var records: [DraftRecord] {
        var byPane: [PaneID: DraftRecord] = [:]
        for record in pending ?? [] { byPane[record.pane] = record }
        for (pane, slot) in slots where !slot.draft.isEmpty {
            if let panes, panes[pane] == nil { continue }
            byPane[pane] = DraftRecord(
                pane: pane, terminal: panes?[pane] ?? byPane[pane]?.terminal,
                text: slot.draft.text, attachments: slot.draft.attachments
            )
        }
        return byPane.values.filter { !$0.isEmpty }.sorted { $0.pane < $1.pane }
    }

    private func scheduleSave() {
        guard store != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self, saveDelay] in
            guard (try? await Task.sleep(for: saveDelay)) != nil else { return }
            self?.save()
        }
    }

    private func save() {
        guard let store else { return }
        let records = records
        guard records != lastSaved else { return }
        do {
            try store.save(records)
            lastSaved = records
            report(nil)
        } catch {
            report(error)
        }
    }

    private func slot(_ pane: PaneID) -> DraftSlot {
        if let slot = slots[pane] { return slot }
        let slot = DraftSlot()
        slots[pane] = slot
        return slot
    }
}

@MainActor @Observable
private final class DraftSlot {
    var draft = PromptDrafts.Draft()
}
