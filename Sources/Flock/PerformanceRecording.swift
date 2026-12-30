import AppKit
import PerfKit

/// Performance recording of the app: signposts and logs always, report files under `<state directory>/perf` only with
/// `FLOCK_PERF=1` (docs/architecture.md, Performance Recording).
@MainActor
enum PerformanceRecording {
    /// From app start to the first committed frame of the first window; nil once measured.
    private static var launch: PerfInterval?

    /// Call once, before the first window exists.
    static func start(directory: URL) {
        let enabled = ProcessInfo.processInfo.environment["FLOCK_PERF"] == "1"
        let aggregator = enabled ? PerfAggregator(directory: directory.appending(path: "perf", directoryHint: .isDirectory)) : nil
        let recorder = SignpostPerfRecorder(subsystem: Bundle.main.bundleIdentifier ?? "dev.flock.Flock", aggregator: aggregator)
        Perf.install(recorder)
        launch = Perf.begin("launch", .launch)
        MainRunLoop.startHangDetection()
        guard let aggregator else { return }
        // Runs until the process exits.
        _ = aggregator.startWriting(every: .seconds(2)) { error in
            recorder.logger(.launch).error("Performance report not written: \(error.localizedDescription, privacy: .public)")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Perf.recorder.flush()
        }
    }

    static func firstWindowAppeared() {
        guard let interval = launch else { return }
        launch = nil
        MainRunLoop.afterCommit { Perf.end(interval) }
    }
}
