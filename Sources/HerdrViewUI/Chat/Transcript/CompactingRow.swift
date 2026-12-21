import AgentKit
import SwiftUI

/// Compaction in progress at the end of the feed; the "Context compacted" divider replaces the row once the compaction
/// item lands in the conversation, so the row uses the same divider shape.
struct CompactingRow: View {
    let trigger: CompactionTrigger?
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            line
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(trigger == .auto ? "Auto-compacting conversation…" : "Compacting conversation…")
            }
            .font(theme.caption).foregroundStyle(.secondary).fixedSize()
            line
        }
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        Rectangle().fill(.separator).frame(height: 1)
    }
}

extension [ConversationBlock] {
    /// Drops a trailing running turn without work: during a compaction after a finished turn, the compacting row
    /// stands for the work, and an empty "Working" row above it would say the same twice.
    func dropping(emptyRunningTurn: Bool) -> [ConversationBlock] {
        guard emptyRunningTurn, case let .work(work)? = last, work.isRunning, work.steps.isEmpty else {
            return self
        }
        return Array(dropLast())
    }
}
