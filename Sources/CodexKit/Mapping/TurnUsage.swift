import AgentKit

extension WireTokenUsage.Breakdown {
    func turnUsage(requests: Int) -> TurnUsage {
        TurnUsage(requests: requests, input: inputTokens, cachedInput: cachedInputTokens, cacheWrite: cacheWriteInputTokens,
                  output: outputTokens, reasoning: reasoningOutputTokens)
    }
}

/// A subscription that starts mid-turn lacks earlier requests. Only count turns seen from their start.
struct LiveTurnUsage {
    let id: String
    private(set) var usage: TurnUsage?

    init(id: String) { self.id = id }

    mutating func add(_ request: WireTokenUsage.Breakdown) {
        guard var sum = usage else {
            usage = request.turnUsage(requests: 1)
            return
        }
        sum.requests = sum.requests.map { $0 + 1 }
        sum.input = sum.input.map { $0 + request.inputTokens }
        sum.cachedInput = sum.cachedInput.map { $0 + request.cachedInputTokens }
        sum.cacheWrite = sum.cacheWrite.flatMap { previous in request.cacheWriteInputTokens.map { previous + $0 } }
        sum.output = sum.output.map { $0 + request.outputTokens }
        sum.reasoning = sum.reasoning.map { $0 + request.reasoningOutputTokens }
        usage = sum
    }
}
