/// Updates that turn one item list into another, for adapters whose source yields whole item lists (a reparsed
/// transcript) rather than changes. Pure.
///
/// Contract:
/// - Applying `updates(from: old, to: new)` to a `Conversation` whose items equal `old` yields items equal to `new`, in
///   the order of `new`; nothing else of the conversation changes.
/// - Never yields `.reset`; yields no updates when `old == new`.
/// - Items in `old` and `new` with equal content are not sent again, as long as the kept items of `old` stay in order
///   at the start of `new`; from the first item out of place on, items are removed and appended again.
/// - Item ids must be unique within each list.
public enum ConversationDiff {
    public static func updates(from old: [ConversationItem], to new: [ConversationItem]) -> [ConversationUpdate] {
        let newIDs = Set(new.map(\.id))
        var removed = Set(old.lazy.map(\.id).filter { !newIDs.contains($0) })
        let kept = old.filter { newIDs.contains($0.id) }
        // `kept` stays in place up to the first item whose id differs from the one at the same position in `new`;
        // the conversation reducer appends unknown ids, so every later item is removed and appended again.
        var prefix = 0
        while prefix < kept.count, kept[prefix].id == new[prefix].id { prefix += 1 }
        removed.formUnion(kept[prefix...].map(\.id))
        let upserts = zip(kept[..<prefix], new).filter { $0 != $1 }.map(\.1) + new[prefix...]
        var updates: [ConversationUpdate] = []
        if !removed.isEmpty { updates.append(.remove(removed)) }
        if !upserts.isEmpty { updates.append(.upsert(Array(upserts))) }
        return updates
    }
}

extension ConversationUpdate {
    package static func snapshotUpdates(
        from previous: Conversation?, to items: [ConversationItem], isComplete: Bool
    ) -> [ConversationUpdate] {
        guard let previous, previous.isComplete == isComplete else { return [.reset(items, isComplete: isComplete)] }
        let changes = ConversationDiff.updates(from: previous.items, to: items)
        // Each update can render separately. Prepending history must never unmount a retained reply.
        if case let .remove(ids) = changes.first, items.contains(where: { ids.contains($0.id) }) {
            return [.reset(items, isComplete: isComplete)]
        }
        return changes
    }
}
