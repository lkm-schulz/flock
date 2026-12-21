import Darwin
import Foundation
import HerdrKit

/// Reads the current PTY size of a pane without changing it.
///
/// Contract: `reader(for:)` resolves the pane once and throws `HerdrError` when Herdr cannot describe the pane, or
/// `TerminalError.unsupported` when its PTY is not readable from this process (remote server, exited shell).
public protocol PaneSizeProbe: Sendable {
    func reader(for pane: PaneID) async throws -> any PaneSizeReader
}

/// Current PTY size of one pane. `read()` is cheap, thread-safe and returns nil once the PTY is gone.
public protocol PaneSizeReader: Sendable {
    func read() -> TerminalSize?
}

/// `PaneSizeProbe` over the PTY device of the pane shell.
///
/// Herdr 0.9.5 reports a pane's rows (`scroll.viewport_rows`) but not its columns, and the layout rects include
/// borders and scrollbars that vary with the split layout. The PTY window size is the authoritative value: the probe
/// takes `shell_pid` from `herdr pane process-info`, looks up the controlling terminal of that process and reads its
/// window size with `TIOCGWINSZ`. Works only when the Herdr server runs on this Mac as the same user.
public struct TTYPaneSizeProbe: PaneSizeProbe {
    public let binary: String

    public init(binary: String) {
        self.binary = binary
    }

    public func reader(for pane: PaneID) async throws -> any PaneSizeReader {
        let output = try await HerdrCommand.run(binary: binary, ["pane", "process-info", "--pane", pane.rawValue])
        guard let pid = try? JSONValue.parse(output)["result"]?["process_info"]?["shell_pid"]?.intValue else {
            throw HerdrError.decoding("pane process-info for \(pane.rawValue) has no shell_pid")
        }
        guard let path = Self.terminalPath(of: Int32(pid)) else {
            throw TerminalError.unsupported("pane \(pane.rawValue) shell \(pid) has no terminal readable on this Mac")
        }
        let reader = try TTYSizeReader(path: path)
        guard reader.read() != nil else {
            throw TerminalError.unsupported("cannot read the window size of \(path)")
        }
        return reader
    }

    /// `/dev/ttysNNN` of the controlling terminal of `pid`, or nil.
    static func terminalPath(of pid: Int32) -> String? {
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &length, nil, 0) == 0, length > 0 else { return nil }
        let device = info.kp_eproc.e_tdev
        guard device != -1, let name = devname(device, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }
}

/// Holds the PTY open read-only and never reads from it, so the pane input is untouched.
final class TTYSizeReader: PaneSizeReader {
    private let descriptor: Int32

    init(path: String) throws {
        descriptor = open(path, O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw TerminalError.unsupported("cannot open \(path): \(String(cString: strerror(errno)))")
        }
    }

    deinit { Darwin.close(descriptor) }

    func read() -> TerminalSize? {
        var size = winsize()
        guard ioctl(descriptor, TIOCGWINSZ, &size) == 0, size.ws_col > 0, size.ws_row > 0 else { return nil }
        return TerminalSize(columns: Int(size.ws_col), rows: Int(size.ws_row))
    }
}

/// One-shot `herdr` invocation.
enum HerdrCommand {
    /// Runs `binary args` and returns stdout. Throws `HerdrError.unavailable` when the binary cannot start and
    /// `HerdrError.transport` with the stderr tail on a non-zero exit.
    static func run(binary: String, _ args: [String]) async throws -> Data {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = args
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch {
                throw HerdrError.unavailable("cannot start \(binary): \(error.localizedDescription)")
            }
            let stdout = out.fileHandleForReading.readDataToEndOfFile()
            let stderr = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let text = String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw HerdrError.transport("herdr \(args.prefix(2).joined(separator: " ")) exited \(process.terminationStatus): \(text.suffix(500))")
            }
            return stdout
        }.value
    }
}
