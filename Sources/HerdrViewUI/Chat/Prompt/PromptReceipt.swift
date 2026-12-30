import AgentKit
import Foundation

/// A sent prompt waiting for its record in the conversation.
///
/// The agent accepts a prompt once the text is in its input (Claude Code: typed into the pane by Herdr); whether the
/// agent submitted the text only shows in the conversation. An item that existed before the send never confirms, so an
/// earlier prompt with the same text does not count. A user prompt that carries a client id (`UserPrompt.clientID`,
/// Codex) confirms only the receipt sent with that id; otherwise pasted file paths precede the text, so a prompt
/// confirms when its text ends the recorded text. Texts compare after `AgentSession.normalizedPromptText`.
struct PromptReceipt: Equatable, Identifiable {
    let id = UUID()
    /// Sent as `PromptSubmission.clientID`.
    let clientID = UUID().uuidString
    let text: String
    /// Attached files, pasted as paths before the text.
    let files: [URL]
    enum SubmissionState {
        case idle, working, queued
    }

    var submissionState: SubmissionState = .idle
    var hasFiles: Bool { !files.isEmpty }
    private let earlierEntries: Set<String>

    init(text: String, files: [URL], before items: [ConversationItem]) {
        self.text = text
        self.files = files
        earlierEntries = Set(items.map(\.id))
    }

    func isConfirmed(by items: [ConversationItem], normalize: (String) -> String) -> Bool {
        items.contains { matches($0, normalize: normalize) }
    }

    /// The item records this prompt: a user prompt (typed or queued while the agent worked) or slash command added
    /// after the send. `normalize` is `AgentSession.normalizedPromptText` of the session.
    func matches(_ item: ConversationItem, normalize: (String) -> String) -> Bool {
        guard !earlierEntries.contains(item.id) else { return false }
        let wanted = normalize(text)
        switch item.content {
        case let .userPrompt(prompt):
            if let recordedID = prompt.clientID { return recordedID == clientID }
            let recorded = normalize(prompt.text)
            return hasFiles ? wanted.isEmpty || recorded.hasSuffix(wanted) : recorded == wanted
        case let .slashCommand(command):
            return wanted.hasPrefix("/") && normalize(command.text) == wanted
        default:
            return false
        }
    }
}

/// Prompts sent from the app and not yet recorded in the conversation, oldest first. The chat shows them as pending
/// bubbles, so a prompt queued while the agent works stays visible until the agent records it.
///
/// Contract: `reconcile` removes each receipt that a conversation item confirms (`PromptReceipt.matches`). One item
/// confirms at most one receipt, the oldest it matches, and never confirms another receipt in a later call, so two sends
/// of the same text need two records.
struct PendingPrompts: Equatable {
    private(set) var receipts: [PromptReceipt] = []
    /// Items that confirmed a receipt.
    private var claimed: Set<String> = []
    /// Item that confirmed the receipt added last; nil while that receipt waits or before any send.
    private(set) var latestConfirmation: String?

    // A prompt can reach the transcript before the agent reports the running turn.
    var confirmedStart: String?

    enum WorkingReservation: Equatable {
        case pending(String)
        case confirmed
    }

    func workingReservation(queued: [QueuedPrompt], lastItem: ConversationItem?) -> WorkingReservation? {
        if let receipt = startingReceipt(queued: queued) { return .pending(receipt.id.uuidString) }
        guard let lastItem, lastItem.id == confirmedStart, case .userPrompt = lastItem.content else { return nil }
        return .confirmed
    }

    var isEmpty: Bool { receipts.isEmpty }

    func awaitsTurnStart(queued: [QueuedPrompt]) -> Bool {
        startingReceipt(queued: queued) != nil
    }

    private func startingReceipt(queued: [QueuedPrompt]) -> PromptReceipt? {
        receipts.first { receipt in
            receipt.submissionState == .idle && !queued.contains { $0.clientID == receipt.clientID }
        }
    }

    mutating func add(_ receipt: PromptReceipt) {
        receipts.append(receipt)
        if receipt.submissionState == .idle { confirmedStart = nil }
        latestConfirmation = nil
    }

    /// A send can precede the server queue update. Claude only reports local receipts.
    func latestQueued(queued: [QueuedPrompt], items: [ConversationItem]) -> PromptSubmission? {
        entries(queued: queued, items: items).last.flatMap { submission(for: $0) }
    }

    func submission(for entry: PendingPromptEntry) -> PromptSubmission? {
        guard let clientID = entry.queuedClientID else { return nil }
        let files = receipts.first { $0.clientID == clientID }?.files ?? entry.files ?? []
        guard files.count == entry.fileCount else { return nil }
        return PromptSubmission(text: entry.text, files: files, clientID: clientID)
    }

    mutating func dismiss(clientID: String) {
        receipts.removeAll { $0.clientID == clientID }
    }

    mutating func restore(_ prompt: PromptSubmission, into draft: inout PromptDrafts.Draft) {
        dismiss(clientID: prompt.clientID)
        draft.text = [prompt.text, draft.text].filter { !$0.isEmpty }.joined(separator: "\n")
        draft.attachments = prompt.files + draft.attachments
    }

    mutating func remove(_ id: PromptReceipt.ID) {
        receipts.removeAll { $0.id == id }
    }

    /// Removes and returns all receipts.
    mutating func removeAll() -> [PromptReceipt] {
        defer { receipts = [] }
        return receipts
    }

    /// Up recalls only queued prompts. A follow-up already on the way to the agent must stay pending.
    mutating func recallQueued(working: Bool, queued: [QueuedPrompt] = [], items: [ConversationItem] = []) -> String? {
        let entries = entries(queued: queued, items: items).filter { $0.isListed || $0.queuedClientID != nil }
        guard working, !entries.isEmpty, !entries.contains(where: { $0.fileCount > 0 }) else { return nil }
        let recalled = Set(entries.compactMap(\.queuedClientID))
        receipts.removeAll { recalled.contains($0.clientID) }
        return entries.map(\.text).joined(separator: "\n")
    }

    /// Pending bubbles in order: the entries of the agent queue (`Conversation.queuedPrompts`), each shown with the
    /// receipt of the same client id when this chat sent it, then the receipts the queue does not list. An entry whose
    /// client id a user prompt of `items` already carries has started and shows as that prompt.
    func entries(queued: [QueuedPrompt], items: [ConversationItem]) -> [PendingPromptEntry] {
        guard !queued.isEmpty else {
            return receipts.map { $0.entry(listed: false) }
        }
        let started = Set(items.compactMap { item in
            if case let .userPrompt(prompt) = item.content { prompt.clientID } else { nil }
        })
        var unlisted = receipts
        var entries: [PendingPromptEntry] = []
        for prompt in queued {
            if let clientID = prompt.clientID, started.contains(clientID) {
                unlisted.removeAll { $0.clientID == clientID }
                continue
            }
            if let index = unlisted.firstIndex(where: { $0.clientID == prompt.clientID }) {
                let receipt = unlisted.remove(at: index)
                entries.append(receipt.entry(listed: true))
            } else {
                entries.append(PendingPromptEntry(
                    id: "queued:\(prompt.id)", text: prompt.text, fileCount: prompt.fileCount,
                    isListed: true, queuedClientID: prompt.clientID, files: prompt.files
                ))
            }
        }
        return entries + unlisted.map { $0.entry(listed: false) }
    }

    mutating func reconcile(with items: [ConversationItem], normalize: (String) -> String) {
        guard let latest = receipts.last?.id else { return }
        var startedTurn = false
        receipts.removeAll { receipt in
            guard let item = items.first(where: { !claimed.contains($0.id) && receipt.matches($0, normalize: normalize) })
            else { return false }
            claimed.insert(item.id)
            if receipt.submissionState == .idle {
                startedTurn = true
                confirmedStart = item.id
            }
            if receipt.id == latest { latestConfirmation = item.id }
            return true
        }
        // Several sends can observe idle before the next status update.
        if startedTurn {
            for index in receipts.indices where receipts[index].submissionState == .idle {
                receipts[index].submissionState = .working
            }
        }
    }

    /// Escape now withdraws a prompt sent from this chat: a receipt waits for its record, or the last of `items` is
    /// the user prompt that confirmed the latest receipt, so no reply followed it. Claude Code then moves the prompt back
    /// into its input instead of interrupting a turn (docs/research/claude-code.md, Withdrawn Prompts).
    func awaitsReply(in items: [ConversationItem]) -> Bool {
        if !receipts.isEmpty { return true }
        guard let last = items.last, case .userPrompt = last.content else { return false }
        return last.id == latestConfirmation
    }

    /// Removes the oldest receipt of `text`, a prompt Claude Code moved back into its input. Whitespace does not count:
    /// the input on screen does not tell a soft wrap from a newline.
    mutating func withdraw(_ text: String) {
        let wanted = Self.squeezed(text)
        guard let index = receipts.firstIndex(where: { Self.squeezed($0.text) == wanted }) else { return }
        receipts.remove(at: index)
    }

    private static func squeezed(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }
}

/// A pending bubble: a prompt in the agent queue, or a prompt sent from this chat that waits for its record.
struct PendingPromptEntry: Equatable, Identifiable {
    /// The receipt id when this chat sent the prompt, so the bubble keeps its identity once the agent lists it.
    let id: String
    let text: String
    let fileCount: Int
    /// The agent lists the prompt in its queue.
    let isListed: Bool
    let queuedClientID: String?
    var files: [URL]?
}

private extension PromptReceipt {
    func entry(listed: Bool) -> PendingPromptEntry {
        PendingPromptEntry(
            id: id.uuidString, text: text, fileCount: files.count, isListed: listed,
            queuedClientID: listed || submissionState == .queued ? clientID : nil
        )
    }
}
