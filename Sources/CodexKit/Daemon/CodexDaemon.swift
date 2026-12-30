import AgentKit
import Foundation

/// Codex app-server daemon of one `CODEX_HOME`, seen through its process instead of its socket.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `runningPID()` is synchronous and cheap (one small file read, one process lookup): the pid recorded in
///   `daemon.pid` when that process still runs and is the recorded one (same start time, so a reused pid never
///   counts); nil otherwise, also when the record lacks a process identity. It says nothing about the socket.
/// - `restart()` restarts the daemon with `codex app-server daemon restart`, which stops the recorded process by pid
///   even when its socket is gone and starts a new daemon. Throws `AgentError.rejected` with the reason when the command
///   cannot run or fails.
public protocol CodexDaemonControl: Sendable {
    func runningPID() -> Int32?
    func restart() async throws
}

/// Process recorded in `$CODEX_HOME/app-server-daemon/daemon.pid` (JSON written by `codex app-server daemon start`).
struct CodexDaemonRecord: Sendable, Hashable {
    var pid: Int32
    /// From `processIdentity` (`startSeconds`, `startMicroseconds`); nil when the record has none.
    var start: ProcessStart?

    static func url(codexHome: URL) -> URL {
        codexHome.appending(path: "app-server-daemon/daemon.pid")
    }

    /// Record of the updater (`daemon pid-update-loop`), in the same format.
    static func updaterURL(codexHome: URL) -> URL {
        codexHome.appending(path: "app-server-daemon/daemon-updater.pid")
    }

    /// Throws `DecodingError` when `data` is not a record with a pid.
    static func parse(_ data: Data) throws -> CodexDaemonRecord {
        struct Wire: Decodable {
            struct Identity: Decodable {
                var startSeconds: Int64?
                var startMicroseconds: Int32?
            }

            var pid: Int32
            var processIdentity: Identity?
        }
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let start = wire.processIdentity.flatMap { identity in
            identity.startSeconds.map { ProcessStart(seconds: $0, microseconds: identity.startMicroseconds ?? 0) }
        }
        return CodexDaemonRecord(pid: wire.pid, start: start)
    }
}

/// `CodexDaemonControl` over `daemon.pid`, a `ProcessTable` and the `codex` CLI.
public struct CodexDaemon: CodexDaemonControl {
    /// Runs `codex` with arguments and environment overrides; returns exit status and combined output.
    public typealias Runner = @Sendable (_ arguments: [String], _ environment: [String: String]) async throws -> (status: Int32, output: String)

    public let codexHome: URL
    private let processes: any ProcessTable
    private let run: Runner

    public init(codexHome: URL, processes: any ProcessTable = SystemProcessTable(), run: @escaping Runner = CodexDaemon.runCodex) {
        self.codexHome = codexHome
        self.processes = processes
        self.run = run
    }

    public func runningPID() -> Int32? { process(at: CodexDaemonRecord.url(codexHome: codexHome))?.pid }

    /// The daemon and, before it, its updater, which restarts a daemon that doesn't respond; empty without a daemon.
    package func runningProcesses() -> [ProcessIdentity] {
        guard let daemon = process(at: CodexDaemonRecord.url(codexHome: codexHome)) else { return [] }
        return [process(at: CodexDaemonRecord.updaterURL(codexHome: codexHome)), daemon].compactMap(\.self)
    }

    private func process(at url: URL) -> ProcessIdentity? {
        guard let data = try? Data(contentsOf: url), let record = try? CodexDaemonRecord.parse(data),
              let start = record.start else { return nil }
        let process = ProcessIdentity(pid: record.pid, start: start)
        return process.isRunning(in: processes) ? process : nil
    }

    public func restart() async throws {
        let arguments = ["app-server", "daemon", "restart"]
        let result: (status: Int32, output: String)
        do {
            result = try await run(arguments, ["CODEX_HOME": codexHome.path])
        } catch let error as AgentError {
            throw error
        } catch {
            throw AgentError.rejected("codex \(arguments.joined(separator: " ")): \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            throw AgentError.rejected("codex \(arguments.joined(separator: " ")) exited with \(result.status): \(Self.errorLine(result.output))")
        }
    }

    /// The `Error:` line of Codex output, else its last line that is not a JSON progress event.
    static func errorLine(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if let error = lines.first(where: { $0.hasPrefix("Error: ") }) { return String(error.dropFirst("Error: ".count)) }
        return lines.last { !$0.isEmpty && !$0.hasPrefix("{") } ?? "no output"
    }

    /// Runs the `codex` that `ExecutableLookup` finds. Output goes to a file, not a pipe: the daemon the command spawns
    /// could inherit a pipe and keep it open.
    public static let runCodex: Runner = { arguments, overrides in
        guard let executable = ExecutableLookup.find("codex") else {
            throw AgentError.rejected("codex: executable not found in PATH, /opt/homebrew/bin, /usr/local/bin, ~/.local/bin or mise shims")
        }
        return try await Task.detached {
            let log = FileManager.default.temporaryDirectory.appending(path: "flock-codex-\(UUID().uuidString).log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: log) }
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = URL(filePath: executable)
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(overrides) { $1 }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = handle
            process.standardError = handle
            try process.run()
            process.waitUntilExit()
            let output = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return (process.terminationStatus, output)
        }.value
    }
}
