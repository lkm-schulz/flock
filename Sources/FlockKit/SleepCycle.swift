import Foundation
import Synchronization

/// Runs the handlers of `SystemPower` for the sleep notices and wake messages of the kernel.
///
/// - The handlers run one after another in the order of the messages. A wake handler that hasn't started when the next
///   sleep begins doesn't run.
/// - A sleep notice without a wake message counts as a cancelled sleep after `cancelledSleep` of awake time, unless
///   `isFullWake` is false or the Mac slept since while `isFullWake` is unknown. After real sleep the kernel sends the
///   message.
package final class SleepCycle: Sendable {
    private struct State {
        var sleeping = false
        /// Changes with every sleep and wake.
        var transition = UUID()
        var sleepHandler: @Sendable () async -> Void = {}
        var wakeHandler: @Sendable () async -> Void = {}
        /// The latest run of a handler, which can outlast the limit.
        var last: Task<Void, Never>?
    }

    private let limit: Duration
    private let cancelledSleep: Duration
    private let isFullWake: @Sendable () -> Bool?
    private let timeAsleep: @Sendable () -> Duration
    private let state = Mutex(State())

    /// `limit` ends the wait for the sleep handler. `isFullWake` is nil while unknown. `timeAsleep` is the total sleep
    /// since the start of the Mac.
    package init(limit: Duration, cancelledSleep: Duration, isFullWake: @escaping @Sendable () -> Bool?,
                 timeAsleep: @escaping @Sendable () -> Duration) {
        self.limit = limit
        self.cancelledSleep = cancelledSleep
        self.isFullWake = isFullWake
        self.timeAsleep = timeAsleep
    }

    /// From the notice until the wake.
    package var isSleeping: Bool { state.withLock(\.sleeping) }

    package func onWillSleep(_ handler: @escaping @Sendable () async -> Void) { state.withLock { $0.sleepHandler = handler } }

    package func onFullWake(_ handler: @escaping @Sendable () async -> Void) { state.withLock { $0.wakeHandler = handler } }

    /// `allow` runs once the sleep handler returned or the limit is over, and lets the Mac sleep.
    package func willSleep(allow: @escaping @Sendable () -> Void) {
        let transition = UUID()
        let asleep = timeAsleep()
        let preparation = state.withLock { state in
            state.sleeping = true
            state.transition = transition
            let task = Task { [last = state.last, handler = state.sleepHandler] in
                await last?.value
                await handler()
            }
            state.last = task
            return task
        }
        Task {
            await wait(for: preparation)
            allow()
            await wakeWithoutMessage(transition, asleep: asleep)
        }
    }

    package func didWake() { wake() }

    private func wake(from transition: UUID? = nil) {
        state.withLock { state in
            guard state.sleeping, transition == nil || state.transition == transition else { return }
            let current = UUID()
            state.sleeping = false
            state.transition = current
            state.last = Task { [last = state.last, handler = state.wakeHandler] in
                await last?.value
                guard self.state.withLock({ $0.transition == current }) else { return }
                await handler()
            }
        }
    }

    /// Paused agents must not depend on the wake message alone, which a cancelled sleep may lack. The suspending clock
    /// stands still during sleep.
    private func wakeWithoutMessage(_ transition: UUID, asleep: Duration) async {
        while state.withLock({ $0.sleeping && $0.transition == transition }) {
            try? await Task.sleep(for: cancelledSleep, clock: .suspending)
            if isFullWake() ?? (timeAsleep() - asleep < .seconds(1)) { wake(from: transition) }
        }
    }

    /// Returns after the end of `work`, or cancels `work` at the limit.
    private func wait(for work: Task<Void, Never>) async {
        let (finished, signal) = AsyncStream<Void>.makeStream()
        Task {
            await work.value
            signal.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: limit)
            signal.finish()
        }
        for await _ in finished {}
        work.cancel()
        deadline.cancel()
    }
}
