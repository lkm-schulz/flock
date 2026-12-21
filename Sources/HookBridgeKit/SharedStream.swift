import Synchronization

/// One subscription to a source stream shared by every consumer, with the latest element for lookups.
///
/// Contract:
/// - `stream()` yields the latest element first when one is known, then every element the source yields.
/// - The source runs while at least one stream is consumed: the first subscriber starts it, the last one leaving
///   cancels it, and the next subscriber starts a new one.
/// - `latest` is the last element while the source runs, `initial` otherwise.
/// - `current()` returns `latest` while the source runs; otherwise the first element of a new subscription, or
///   `initial` when the source ends without one.
public final class SharedStream<Element: Sendable>: Sendable {
    private struct State {
        var latest: Element
        var known = false
        var subscribers: [Int: AsyncStream<Element>.Continuation] = [:]
        var nextID = 0
        var task: Task<Void, Never>?
    }

    private let initial: Element
    private let source: @Sendable () -> AsyncStream<Element>
    private let state: Mutex<State>

    public init(initial: Element, source: @escaping @Sendable () -> AsyncStream<Element>) {
        self.initial = initial
        self.source = source
        state = Mutex(State(latest: initial))
    }

    public var latest: Element { state.withLock(\.latest) }

    public func current() async -> Element {
        if let latest = state.withLock({ $0.known ? $0.latest : nil }) { return latest }
        for await element in stream() { return element }
        return initial
    }

    public func stream() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream()
        let id = state.withLock { state in
            let id = state.nextID
            state.nextID += 1
            if state.known { continuation.yield(state.latest) }
            state.subscribers[id] = continuation
            if state.task == nil {
                let source = source
                state.task = Task { [weak self] in
                    for await element in source() {
                        guard let self else { return }
                        self.publish(element)
                    }
                }
            }
            return id
        }
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        return stream
    }

    private func publish(_ element: Element) {
        state.withLock { state in
            state.latest = element
            state.known = true
            for continuation in state.subscribers.values { continuation.yield(element) }
        }
    }

    private func remove(_ id: Int) {
        state.withLock { state in
            state.subscribers[id] = nil
            guard state.subscribers.isEmpty else { return }
            state.task?.cancel()
            state.task = nil
            state.known = false
            state.latest = initial
        }
    }
}
