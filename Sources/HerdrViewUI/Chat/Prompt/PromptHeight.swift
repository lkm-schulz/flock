import CoreGraphics

/// Maximum height of the prompt input as a fraction of the chat height; the user drags the top edge of the prompt bar
/// to change the fraction.
struct PromptHeightLimit: Equatable {
    static let defaultFraction = 0.4
    static let fractionRange = 0.15...0.75
    /// Lines the input always shows before it scrolls, however short the chat.
    static let minimumLines: CGFloat = 3

    /// Fraction of the chat height; nil is `defaultFraction`.
    var fraction: Double?

    /// Maximum input height in a chat `available` points high, at least `minimumLines` lines of `lineHeight`.
    func maximum(available: CGFloat, lineHeight: CGFloat) -> CGFloat {
        let share = available * CGFloat(fraction ?? Self.defaultFraction)
        return max(share, lineHeight * Self.minimumLines).rounded(.down)
    }

    /// Limit after dragging the top edge from a maximum of `start` by `translation` points (negative is upwards).
    func dragged(from start: CGFloat, by translation: CGFloat, available: CGFloat) -> PromptHeightLimit {
        guard available > 0 else { return self }
        let proposed = Double((start - translation) / available)
        return PromptHeightLimit(fraction: min(max(proposed, Self.fractionRange.lowerBound), Self.fractionRange.upperBound))
    }

    /// Height of input content `used` points high: the content height up to the maximum.
    static func height(used: CGFloat, lineHeight: CGFloat, maximum: CGFloat) -> CGFloat {
        min(max(used, lineHeight), maximum).rounded(.up)
    }
}
