/// Maximum width of the chat transcript and prompt bar.
public enum ChatWidth: String, Sendable, Hashable, CaseIterable, Codable {
    case narrow, medium, wide, full

    /// Points; nil for `full`, the whole split width.
    public var points: Double? {
        switch self {
        case .narrow: 680
        case .medium: 860
        case .wide: 1100
        case .full: nil
        }
    }

    public var title: String {
        switch self {
        case .narrow: "Narrow"
        case .medium: "Medium"
        case .wide: "Wide"
        case .full: "Full width"
        }
    }
}
