import Foundation

/// Prompt recall for `history:previous` and `history:next`, like shell history. Pure.
///
/// Contract:
/// - `entries` are earlier prompts, oldest first; consecutive duplicates count once.
/// - `move(by:draft:)` with -1 steps back, +1 forward; it returns the text to show, or nil when the press does not
///   belong to history (the caller passes the key on, e.g. to move the cursor in a multi-line draft).
/// - Recall starts only from an empty draft or from a draft still equal to the recalled entry; editing a recalled
///   entry ends recall. The first step back remembers nothing else: stepping forward past the newest entry returns
///   an empty draft.
public struct PromptHistory: Sendable, Hashable {
    public private(set) var entries: [String]
    /// Index into `entries` of the recalled prompt; nil while not recalling.
    public private(set) var position: Int?

    public init(_ prompts: [String] = []) {
        entries = []
        position = nil
        update(prompts)
    }

    /// Replaces the entries; a recall in progress ends when its entry no longer exists.
    public mutating func update(_ prompts: [String]) {
        var unique: [String] = []
        for prompt in prompts where !prompt.isEmpty && prompt != unique.last { unique.append(prompt) }
        if unique != entries {
            if let position, position < unique.count, unique[position] == entries[position] {
                // Appended prompts keep the recalled entry at its index.
            } else {
                position = nil
            }
            entries = unique
        }
    }

    public mutating func move(by offset: Int, draft: String) -> String? {
        if let position, entries[position] != draft { self.position = nil }
        guard position != nil || draft.isEmpty else { return nil }
        let current = position ?? entries.count
        let next = current + offset
        if next >= entries.count {
            guard position != nil else { return nil }
            position = nil
            return ""
        }
        guard next >= 0 else { return nil }
        position = next
        return entries[next]
    }
}
