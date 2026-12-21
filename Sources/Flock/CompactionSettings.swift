import FlockKit
import SwiftUI

struct CompactionSettings: View {
    private typealias Key = IdleCompaction.Key
    @AppStorage(Key.enabled) private var enabled = false
    @AppStorage(Key.minutes) private var minutes = IdleCompaction().minutes
    @AppStorage(Key.absolute) private var absolute = false
    @AppStorage(Key.percent) private var percent = IdleCompaction().percent
    @AppStorage(Key.tokens) private var tokens = IdleCompaction().tokens

    var body: some View {
        Section {
            Toggle("Compact while idle", isOn: $enabled)
            if enabled {
                threshold("Idle time (minutes)", value: $minutes, range: IdleCompaction.minuteRange)
                Picker("Context threshold", selection: $absolute) {
                    Text("Percentage").tag(false)
                    Text("Tokens").tag(true)
                }
                .pickerStyle(.segmented)
                if absolute {
                    threshold("Context size", value: $tokens, range: 1...Int.max, unit: .thousands)
                } else {
                    threshold("Context used (%)", value: $percent, range: 1...100)
                }
            }
        } header: {
            Text("Compaction")
        } footer: {
            Text("Claude Code and Codex compact once per idle period when both thresholds are met.")
        }
    }

    private func threshold(
        _ label: String, value: Binding<Int>, range: ClosedRange<Int>, unit: IdleCompaction.Unit = .whole
    ) -> some View {
        let displayed = Binding<Decimal>(
            get: { unit.display(value.wrappedValue) },
            set: { amount in
                if let count = unit.count(amount, in: range) { value.wrappedValue = count }
            }
        )
        let digits = unit == .thousands ? 3 : 0
        return LabeledContent {
            TextField(label, value: displayed, format: .number.precision(.fractionLength(0...digits)))
                .multilineTextAlignment(.trailing)
                .labelsHidden()
            if unit == .thousands { Text("k tokens") }
            Stepper(label, value: value, in: range, step: unit.rawValue)
                .labelsHidden()
        } label: {
            Text(label).fixedSize()
        }
    }
}
