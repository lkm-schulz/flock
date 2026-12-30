import SwiftUI

extension View {
    /// Look of every number text field in settings: bordered, trailing digits, label hidden.
    package func numberFieldStyle(width: CGFloat = 52) -> some View {
        labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: width)
    }
}

/// Editable number with a unit and a stepper, for settings rows. Typed text applies on Return, on focus loss, and when
/// the row disappears; numbers outside `range` move to the nearest bound, other text restores the current value.
struct NumberField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var fractionDigits = 0
    let unit: String

    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField(title, text: Binding { draft ?? Self.format(value, fractionDigits: fractionDigits) } set: { draft = $0 })
                .numberFieldStyle()
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { if !focused { commit() } }
                .onDisappear(perform: commit)
            Text(unit).foregroundStyle(.secondary)
            // A click on the stepper keeps the field focused, so steps start from the typed number.
            Stepper(title, value: Binding { typed ?? value } set: { draft = nil; value = $0 }, in: range, step: step)
                .labelsHidden()
        }
        .fixedSize()
    }

    private var typed: Double? {
        draft.flatMap { Self.parse($0, in: range, fractionDigits: fractionDigits) }
    }

    private func commit() {
        // An unedited field keeps a stored value with more digits than shown.
        if let typed, draft != Self.format(value, fractionDigits: fractionDigits) { value = typed }
        draft = nil
    }

    static func format(_ value: Double, fractionDigits: Int) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...fractionDigits)))
    }

    /// Number in `text`, with either decimal separator, rounded to `fractionDigits` and clamped to `range`.
    static func parse(_ text: String, in range: ClosedRange<Double>, fractionDigits: Int) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let number = Double(normalized), number.isFinite else { return nil }
        let scale = pow(10, Double(fractionDigits))
        return min(max((number * scale).rounded() / scale, range.lowerBound), range.upperBound)
    }
}
