import Synchronization

/// Fan-out of values to every live stream; used by the fakes. Thread-safe.
/// Streams register synchronously, so a value sent right after `stream()` returns reaches that stream.
public final class Broadcast<Element: Sendable>: Sendable {
    private struct Sink: Sendable {
        let yield: @Sendable (Element) -> Void
        let finish: @Sendable ((any Error)?) -> Void
    }

    private let state = Mutex<(next: Int, sinks: [Int: Sink])>((0, [:]))

    public init() {}

    /// New stream; `initial` is yielded first when non-nil.
    public func stream(initial: Element? = nil) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            if let initial { continuation.yield(initial) }
            register(Sink(yield: { continuation.yield($0) }, finish: { continuation.finish(throwing: $0) })) { id in
                continuation.onTermination = { [weak self] _ in self?.remove(id) }
            }
        }
    }

    /// Same as `stream(initial:)`; a failure finishes the stream normally.
    public func nonThrowingStream(initial: Element? = nil) -> AsyncStream<Element> {
        AsyncStream { continuation in
            if let initial { continuation.yield(initial) }
            register(Sink(yield: { continuation.yield($0) }, finish: { _ in continuation.finish() })) { id in
                continuation.onTermination = { [weak self] _ in self?.remove(id) }
            }
        }
    }

    public var subscriberCount: Int { state.withLock { $0.sinks.count } }

    public func send(_ value: Element) {
        for sink in state.withLock({ Array($0.sinks.values) }) { sink.yield(value) }
    }

    public func finish(throwing error: (any Error)? = nil) {
        let all = state.withLock { state in
            defer { state.sinks = [:] }
            return Array(state.sinks.values)
        }
        for sink in all { sink.finish(error) }
    }

    private func register(_ sink: Sink, then: (Int) -> Void) {
        let id = state.withLock { state in
            state.next += 1
            state.sinks[state.next] = sink
            return state.next
        }
        then(id)
    }

    private func remove(_ id: Int) {
        _ = state.withLock { $0.sinks.removeValue(forKey: id) }
    }
}
