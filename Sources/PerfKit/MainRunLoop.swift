import CoreFoundation
import Foundation

/// Main run-loop observation for measurements: hang detection and "after this frame commits" callbacks.
@MainActor
public enum MainRunLoop {
    private static var hangObserver: CFRunLoopObserver?

    /// Reports every main run-loop slice longer than `threshold` to `Perf.recorder.hang`.
    ///
    /// A slice is the work between two observer points (after waking, before timers, before waiting): one pass of the
    /// run loop, during which the main thread handles no input. A slice that never ends (a deadlock) is not reported.
    /// Cost per pass: one clock read per observer point. Idempotent.
    public static func startHangDetection(threshold: Duration = .milliseconds(100)) {
        guard hangObserver == nil else { return }
        let limit = UInt64(threshold.components.seconds) * 1_000_000_000
            + UInt64(threshold.components.attoseconds / 1_000_000_000)
        var sliceStart: UInt64 = 0
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { _, activity in
            let now = PerfClock.now()
            if sliceStart != 0, now &- sliceStart >= limit { Perf.recorder.hang(start: sliceStart, end: now) }
            sliceStart = activity == .beforeWaiting || activity == .exit ? 0 : now
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        hangObserver = observer
    }

    /// Runs `body` once, at the end of the current main run-loop pass, after Core Animation committed the frame that
    /// pass produced (the commit observer runs before waiting with a lower order).
    public static func afterCommit(_ body: @escaping @MainActor () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, false, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated { body() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}
