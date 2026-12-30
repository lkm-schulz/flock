import Darwin

/// Start time of a process, as the kernel records it (`kinfo_proc.kp_proc.p_starttime`); with the pid it identifies one
/// process across pid reuse.
public struct ProcessStart: Sendable, Hashable, Codable {
    public var seconds: Int64
    public var microseconds: Int32

    public init(seconds: Int64, microseconds: Int32) {
        self.seconds = seconds
        self.microseconds = microseconds
    }
}

/// One process, distinct from every earlier and later process with the same pid.
public struct ProcessIdentity: Sendable, Hashable, Codable {
    public let pid: Int32
    public let start: ProcessStart

    public init(pid: Int32, start: ProcessStart) {
        self.pid = pid
        self.start = start
    }

    /// The process that runs as `pid` now; nil when none does.
    public init?(running pid: Int32, in processes: any ProcessTable = SystemProcessTable()) {
        guard let start = processes.start(of: pid) else { return nil }
        self.init(pid: pid, start: start)
    }

    public func isRunning(in processes: any ProcessTable = SystemProcessTable()) -> Bool {
        processes.start(of: pid) == start
    }
}

extension ProcessIdentity {
    /// Runs, but a signal such as `SIGSTOP` holds it.
    package var isStopped: Bool {
        guard let info = SystemProcessTable.info(of: pid) else { return false }
        return info.start == start && info.state == SSTOP
    }
}

/// Read access to the processes of the machine.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `start(of:)` is synchronous: the start time of the live process `pid`, nil when no such process runs (a zombie
///   counts as ended).
public protocol ProcessTable: Sendable {
    func start(of pid: Int32) -> ProcessStart?
}

/// `ProcessTable` over `sysctl` `KERN_PROC_PID`.
public struct SystemProcessTable: ProcessTable {
    public init() {}

    public func start(of pid: Int32) -> ProcessStart? { Self.info(of: pid)?.start }

    fileprivate static func info(of pid: Int32) -> (start: ProcessStart, state: Int32)? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        // A pid without process succeeds with size 0.
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        guard info.kp_proc.p_stat != SZOMB else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return (ProcessStart(seconds: Int64(start.tv_sec), microseconds: Int32(start.tv_usec)), Int32(info.kp_proc.p_stat))
    }
}
