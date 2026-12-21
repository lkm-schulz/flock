import HookBridgeKit
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct SharedStreamTests {
    final class Source: Sendable {
        let starts = Mutex(0)
        let stops = Mutex(0)
        let continuation = Mutex<AsyncStream<Int>.Continuation?>(nil)

        func stream() -> AsyncStream<Int> {
            starts.withLock { $0 += 1 }
            let (stream, continuation) = AsyncStream<Int>.makeStream()
            continuation.onTermination = { [weak self] _ in self?.stops.withLock { $0 += 1 } }
            self.continuation.withLock { $0 = continuation }
            return stream
        }

        func send(_ value: Int) { _ = continuation.withLock { $0?.yield(value) } }
    }

    @Test func subscribersShareOneSourceAndLateOnesGetLatest() async throws {
        let source = Source()
        let shared = SharedStream(initial: 0) { source.stream() }
        var first: AsyncStream<Int>.Iterator? = shared.stream().makeAsyncIterator()
        var second: AsyncStream<Int>.Iterator? = shared.stream().makeAsyncIterator()
        while source.continuation.withLock({ $0 == nil }) { await Task.yield() }
        source.send(1)
        #expect(await first?.next() == 1)
        #expect(await second?.next() == 1)
        #expect(shared.latest == 1)
        #expect(await shared.current() == 1)
        var late = shared.stream().makeAsyncIterator()
        #expect(await late.next() == 1)
        #expect(source.starts.withLock { $0 } == 1)

        first = nil
        second = nil
        _ = late
        late = AsyncStream<Int> { $0.finish() }.makeAsyncIterator()
        let deadline = ContinuousClock.now + .seconds(5)
        while source.stops.withLock({ $0 }) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(source.stops.withLock { $0 } == 1)
        #expect(shared.latest == 0)
    }
}
