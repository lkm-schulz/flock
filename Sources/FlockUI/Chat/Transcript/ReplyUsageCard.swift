import AgentKit
import SwiftUI

struct ReplyUsageCard: View {
    let usage: TurnUsage

    var body: some View {
        Grid(alignment: .leading) {
            GridRow {
                Text("Usage").fontWeight(.semibold)
                Text("Totals this turn").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            }
            Divider()
            count("Model requests", usage.requests)
            count("Input", usage.input)
            count("Cached input", usage.cachedInput)
            count("Uncached input", usage.uncachedInput)
            // Codex always reports 0, even when a request fills the cache.
            if usage.cacheWrite != 0 {
                count("Cache writes", usage.cacheWrite)
            }
            if let rate = usage.cacheHitRate {
                GridRow {
                    Text("Cache hit rate").foregroundStyle(.secondary)
                    Text(rate, format: .percent.precision(.fractionLength(0...1)))
                }
            }
            if usage.output != nil || usage.reasoning != nil {
                Divider()
                count("Output", usage.output)
                count("Reasoning", usage.reasoning)
            }
        }
        .monospacedDigit()
        .textSelection(.enabled)
        .fixedSize()
        .padding()
    }

    @ViewBuilder private func count(_ label: LocalizedStringKey, _ value: Int?) -> some View {
        if let value {
            GridRow {
                Text(label).foregroundStyle(.secondary)
                Text(value, format: .number)
            }
        }
    }
}
