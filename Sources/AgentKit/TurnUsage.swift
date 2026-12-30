/// Totals across model requests in one turn. Missing counts are unknown.
public struct TurnUsage: Sendable, Hashable, Codable {
    /// Model requests in the turn. Each request sends the whole context again, so `input` grows with the count.
    public var requests: Int?
    /// Includes cache reads and writes.
    public var input: Int?
    public var cachedInput: Int?
    public var cacheWrite: Int?
    /// Includes reasoning when the provider counts reasoning as output.
    public var output: Int?
    public var reasoning: Int?

    public init(
        requests: Int? = nil, input: Int? = nil, cachedInput: Int? = nil, cacheWrite: Int? = nil,
        output: Int? = nil, reasoning: Int? = nil
    ) {
        self.requests = requests
        self.input = input
        self.cachedInput = cachedInput
        self.cacheWrite = cacheWrite
        self.output = output
        self.reasoning = reasoning
    }

    public var uncachedInput: Int? {
        guard let input, let cachedInput, cachedInput >= 0, cachedInput <= input else { return nil }
        return input - cachedInput
    }

    public var cacheHitRate: Double? {
        guard let input, input > 0, let cachedInput, uncachedInput != nil else { return nil }
        return Double(cachedInput) / Double(input)
    }
}
