import FlockKit
import HerdrViewUI
import SwiftUI

struct CompactionSettings: View {
    private typealias Key = IdleCompaction.Key
    @AppStorage(Key.enabled) private var enabled = IdleCompaction().enabled
    @AppStorage(Key.minutes) private var minutes = IdleCompaction().minutes
    @AppStorage(Key.absolute) private var absolute = IdleCompaction().absolute
    @AppStorage(Key.percent) private var percent = IdleCompaction().percent
    @AppStorage(Key.tokens) private var tokens = IdleCompaction().tokens

    var body: some View {
        Section {
            Toggle("Compact while idle", isOn: $enabled)
            if enabled {
                threshold("Idle time", value: $minutes, range: IdleCompaction.minuteRange, suffix: "minutes")
                Picker("Context threshold", selection: $absolute) {
                    Text("Percentage").tag(false)
                    Text("Tokens").tag(true)
                }
                .pickerStyle(.segmented)
                if absolute {
                    threshold("Context size", value: $tokens, range: 1...Int.max, unit: .thousands, suffix: "k tokens")
                } else {
                    threshold("Context used", value: $percent, range: 1...100, suffix: "%")
                }
            }
        } header: {
            Text("Compaction")
        } footer: {
            let lifetime = PromptCacheLifetime.current()
            let limits = [Provider.claude, .codex].filter { enabled && minutes >= lifetime.minutes(for: $0) }
            if limits.isEmpty {
                Text("Claude Code and Codex compact once per idle period when both thresholds are met.")
            } else {
                ForEach(limits, id: \.self) { provider in
                    Text("To compact with \(provider.name), set idle time below \(lifetime.minutes(for: provider)) minutes.")
                }
            }
        }
    }

    private func threshold(
        _ label: String, value: Binding<Int>, range: ClosedRange<Int>, unit: IdleCompaction.Unit = .whole,
        suffix: String
    ) -> some View {
        let displayed = Binding<Decimal>(
            get: { unit.display(value.wrappedValue) },
            set: { amount in
                if let count = unit.count(amount, in: range) { value.wrappedValue = count }
            }
        )
        let digits = unit == .thousands ? 3 : 0
        return LabeledContent {
            HStack(spacing: 6) {
                TextField(label, value: displayed, format: .number.precision(.fractionLength(0...digits)))
                    .numberFieldStyle(width: unit == .thousands ? 76 : 52)
                Text(suffix).foregroundStyle(.secondary)
                Stepper(label, value: value, in: range, step: unit.rawValue)
                    .labelsHidden()
            }
            .fixedSize()
        } label: {
            Text(label).fixedSize()
        }
    }
}
