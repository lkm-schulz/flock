import Foundation
import Synchronization

/// Continuations of the streams one source feeds. Thread-safe; a terminated stream leaves the set.
final class Subscribers<Element: Sendable>: Sendable {
    private let continuations = Mutex<[UUID: AsyncThrowingStream<Element, Error>.Continuation]>([:])

    /// A new stream; `initial` runs under no lock before the stream joins, so its elements come first.
    func stream(initial: [Element] = []) -> AsyncThrowingStream<Element, Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, Error>.makeStream()
        for element in initial { continuation.yield(element) }
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.continuations.withLock { $0.removeValue(forKey: id) } }
        return stream
    }

    var isEmpty: Bool { continuations.withLock { $0.isEmpty } }

    func yield(_ element: Element) {
        for continuation in continuations.withLock({ Array($0.values) }) { continuation.yield(element) }
    }

    func finish(throwing error: Error? = nil) {
        let all = continuations.withLock { state in
            defer { state = [:] }
            return Array(state.values)
        }
        for continuation in all { continuation.finish(throwing: error) }
    }
}

extension AsyncThrowingStream where Failure == Error, Element: Sendable {
    /// The elements as a non-throwing stream that ends at the first error.
    func nonThrowing() -> AsyncStream<Element> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    for try await element in self { continuation.yield(element) }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension AsyncStream where Element: Sendable {
    /// The elements as a throwing stream that never throws.
    func throwing() -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                for await element in self { continuation.yield(element) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
