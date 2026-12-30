import Dispatch
import Synchronization

/// Area of the app a measurement belongs to; one signpost and log category per case.
public enum PerfCategory: Int, Sendable, CaseIterable, Codable {
    case launch, pane, transcript, chat, views, markdown, herdr, live, terminal, hang

    /// Category name in signposts, logs and reports.
    public var name: String {
        switch self {
        case .launch: "launch"
        case .pane: "pane"
        case .transcript: "transcript"
        case .chat: "chat"
        case .views: "views"
        case .markdown: "markdown"
        case .herdr: "herdr"
        case .live: "live"
        case .terminal: "terminal"
        case .hang: "hang"
        }
    }
}

/// An interval started by `PerfRecorder.begin`; pass it to `PerfRecorder.end` exactly once.
public struct PerfInterval: Sendable {
    public let name: StaticString
    public let category: PerfCategory
    /// Start in `PerfClock` nanoseconds.
    public let start: UInt64
    /// Recorder-specific identity (the signpost ID of `SignpostPerfRecorder`).
    public let token: UInt64

    public init(name: StaticString, category: PerfCategory, start: UInt64, token: UInt64) {
        self.name = name
        self.category = category
        self.start = start
        self.token = token
    }
}

/// Monotonic clock of every measurement: nanoseconds of system uptime, excluding sleep (`mach_absolute_time`).
public enum PerfClock {
    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

/// Sink of performance measurements: intervals, counted events and main-thread hangs.
///
/// Contract:
/// - Isolation: `Sendable`; every method is callable from any thread or actor and never blocks on I/O.
/// - Cost: when nothing records (no Instruments trace, no aggregation), each call costs at most a clock read, an
///   uncontended lock and a disabled signpost check; callers may instrument hot paths (view bodies, per-line loops).
/// - Names are static strings; one name always belongs to one category. An interval name and an event name never
///   coincide.
/// - `end` takes an interval from `begin` of the same recorder; an interval ended twice or never is a caller bug that
///   only skews the numbers.
/// - `units` is a size the caller chooses per name (lines, bytes, rows); reports sum it. Zero means none.
/// - `hang` takes a main run-loop slice that exceeded the hang threshold, in `PerfClock` nanoseconds.
/// - `flush` writes the aggregated report now when the recorder keeps one; `reset` drops the aggregated numbers.
///   Both are no-ops otherwise.
public protocol PerfRecorder: Sendable {
    func begin(_ name: StaticString, _ category: PerfCategory) -> PerfInterval
    func end(_ interval: PerfInterval, units: Int)
    func event(_ name: StaticString, _ category: PerfCategory, units: Int)
    func hang(start: UInt64, end: UInt64)
    func flush()
    func reset()
}

/// Records nothing; the recorder until the composition root installs one.
public struct NoPerfRecorder: PerfRecorder {
    public init() {}
    public func begin(_ name: StaticString, _ category: PerfCategory) -> PerfInterval {
        PerfInterval(name: name, category: category, start: 0, token: 0)
    }

    public func end(_ interval: PerfInterval, units: Int) {}
    public func event(_ name: StaticString, _ category: PerfCategory, units: Int) {}
    public func hang(start: UInt64, end: UInt64) {}
    public func flush() {}
    public func reset() {}
}

/// Process-wide access to the installed `PerfRecorder`.
///
/// Measurements sit deep in core types (parsers, file followers) that have no service injection; a process-wide
/// recorder, like `os.Logger`, keeps their initializers unchanged. The composition root alone calls `install`, once,
/// before the first window; tests never install one, so they measure into `NoPerfRecorder`.
public enum Perf {
    private static let installed = Mutex<any PerfRecorder>(NoPerfRecorder())

    public static var recorder: any PerfRecorder { installed.withLock { $0 } }

    public static func install(_ recorder: any PerfRecorder) {
        installed.withLock { $0 = recorder }
    }

    public static func begin(_ name: StaticString, _ category: PerfCategory) -> PerfInterval {
        recorder.begin(name, category)
    }

    public static func end(_ interval: PerfInterval, units: Int = 0) {
        recorder.end(interval, units: units)
    }

    public static func event(_ name: StaticString, _ category: PerfCategory, units: Int = 0) {
        recorder.event(name, category, units: units)
    }

    /// Runs `body` inside interval `name`.
    public static func measure<T, E: Error>(
        _ name: StaticString, _ category: PerfCategory, _ body: () throws(E) -> T
    ) throws(E) -> T {
        let recorder = recorder
        let interval = recorder.begin(name, category)
        defer { recorder.end(interval, units: 0) }
        return try body()
    }
}
