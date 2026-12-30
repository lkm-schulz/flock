import CoreGraphics

/// Maximum height of the prompt input as a fraction of the chat height; the user drags the top edge of the prompt bar
/// to change the fraction.
struct PromptHeightLimit: Equatable {
    static let defaultFraction = fractionRange.upperBound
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

    /// Below the smallest adjustable limit, follow the pointer without changing the saved limit.
    func dragged(from start: CGFloat, by translation: CGFloat, available: CGFloat, lineHeight: CGFloat)
        -> (height: CGFloat, limit: PromptHeightLimit) {
        guard available > 0 else { return (start, self) }
        let minimum = PromptHeightLimit(fraction: Self.fractionRange.lowerBound)
            .maximum(available: available, lineHeight: lineHeight)
        let maximum = PromptHeightLimit().maximum(available: available, lineHeight: lineHeight)
        let height = min(max(start - translation, min(start, minimum)), maximum)
        guard height >= minimum, height != start else { return (height, self) }
        let fraction = min(max(height / available, Self.fractionRange.lowerBound), Self.fractionRange.upperBound)
        return (height, PromptHeightLimit(fraction: fraction))
    }

    /// Height of input content `used` points high: the content height up to the maximum.
    static func height(used: CGFloat, lineHeight: CGFloat, maximum: CGFloat) -> CGFloat {
        min(max(used, lineHeight), maximum).rounded(.up)
    }
}
