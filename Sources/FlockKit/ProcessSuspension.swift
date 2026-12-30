import CodexKit
import Foundation
import Synchronization

/// Processes whose suspension keeps an agent from working.
struct AgentProcesses: Sendable {
    /// One group serves all sessions of the agent, so that the sessions can only be suspended together.
    let shared: Bool
    /// In the order of suspension.
    let processes: [ProcessIdentity]
}

/// Suspends and continues agent processes. Children of the processes, such as running commands, continue.
///
/// Contract:
/// - `suspend` and `resume` return without waiting for the processes. A process that ended, or whose pid now belongs to
///   another process, gets no signal.
/// - `suspend` of a suspended group changes nothing. It throws, and leaves the group running, when the group can't be recorded.
/// - `terminate` ends a suspended group without letting it continue its work first.
/// - `releaseLeftovers` handles the groups a service left suspended when it ended: a shared group continues, the
///   processes of a single session end unless they run again. It logs unreadable records and releases the others. Call
///   it before starting agents.
protocol ProcessSuspending: Sendable {
    func isSuspended(_ group: ProcessGroup) -> Bool
    func suspend(_ group: ProcessGroup, _ processes: [ProcessIdentity]) throws
    func resume(_ group: ProcessGroup)
    func terminate(_ group: ProcessGroup)
    func releaseLeftovers()
}

enum ProcessGroup: Hashable, Codable, Sendable {
    case session(String)
    /// The Codex daemon and its updater.
    case codex
}

/// `ProcessSuspending` with `SIGSTOP` and `SIGCONT`. Records the suspended processes in `file` before the first signal.
final class SignalSuspension: ProcessSuspending {
    private struct Entry: Encodable {
        let group: ProcessGroup
        let processes: [ProcessIdentity]
    }

    /// `Entry` as far as readable, for example of another version.
    private struct SavedEntry: Decodable {
        private enum Key: CodingKey { case group, processes }
        private struct Lossy<Value: Decodable>: Decodable {
            let value: Value?
            init(from decoder: any Decoder) { value = try? Value(from: decoder) }
        }
        let group: ProcessGroup?
        let processes: [ProcessIdentity]
        let isComplete: Bool

        init(from decoder: any Decoder) {
            let fields = try? decoder.container(keyedBy: Key.self)
            group = try? fields?.decode(ProcessGroup.self, forKey: .group)
            let saved = try? fields?.decode([Lossy<ProcessIdentity>].self, forKey: .processes)
            processes = saved?.compactMap(\.value) ?? []
            isComplete = group != nil && saved != nil && processes.count == saved?.count
        }
    }

    private let file: URL
    private let sharedProcesses: @Sendable () -> [ProcessIdentity]
    private let suspended = Mutex<[ProcessGroup: [ProcessIdentity]]>([:])

    /// `sharedProcesses` finds the processes of the shared group when the record is unreadable.
    init(file: URL = FlockPaths.directory.appending(path: "suspended-processes.json"),
         sharedProcesses: @escaping @Sendable () -> [ProcessIdentity] = { [] }) {
        self.file = file
        self.sharedProcesses = sharedProcesses
    }

    func isSuspended(_ group: ProcessGroup) -> Bool { suspended.withLock { $0[group] != nil } }

    func suspend(_ group: ProcessGroup, _ processes: [ProcessIdentity]) throws {
        try suspended.withLock { groups in
            guard groups[group] == nil, !processes.isEmpty else { return }
            var next = groups
            next[group] = processes
            try save(next)
            groups = next
            for process in processes { Self.send(SIGSTOP, to: process) }
        }
    }

    func resume(_ group: ProcessGroup) { release(group) { Self.send(SIGCONT, to: $0) } }

    func terminate(_ group: ProcessGroup) { release(group, Self.end) }

    func releaseLeftovers() {
        do {
            let data = try Data(contentsOf: file)
            let entries: [SavedEntry]
            do { entries = try JSONDecoder().decode([SavedEntry].self, from: data) }
            catch {
                Self.log("unreadable record \(String(decoding: data.prefix(1_000), as: UTF8.self)): \(error)")
                entries = []
            }
            for entry in entries {
                if !entry.isComplete { Self.log("record partly unreadable: \(String(decoding: data.prefix(1_000), as: UTF8.self))") }
                for process in entry.processes.reversed() {
                    // The record can be outdated, so a process that runs again keeps running. A process of an unknown
                    // group continues: ending it could end a shared one.
                    if case .session = entry.group { if process.isStopped { Self.end(process) } }
                    else { Self.send(SIGCONT, to: process) }
                }
            }
            if entries.isEmpty || entries.contains(where: { !$0.isComplete }) { continueSharedProcesses() }
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            Self.log("couldn't read or remove the record: \(error.localizedDescription)")
            continueSharedProcesses()
        }
    }

    private func continueSharedProcesses() {
        for process in sharedProcesses().reversed() { Self.send(SIGCONT, to: process) }
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("flockd: suspended processes: \(message)\n".utf8))
    }

    private func release(_ group: ProcessGroup, _ signal: (ProcessIdentity) -> Void) {
        suspended.withLock { groups in
            guard let processes = groups.removeValue(forKey: group) else { return }
            processes.reversed().forEach(signal)
            // An outdated record is harmless: `releaseLeftovers` ends only processes that are still stopped.
            do { try save(groups) } catch { Self.log("couldn't update the record: \(error.localizedDescription)") }
        }
    }

    private func save(_ groups: [ProcessGroup: [ProcessIdentity]]) throws {
        guard !groups.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(groups.map { Entry(group: $0.key, processes: $0.value) }).write(to: file, options: .atomic)
    }

    /// A suspended process handles the termination only once it continues.
    private static func end(_ process: ProcessIdentity) {
        send(SIGTERM, to: process)
        send(SIGCONT, to: process)
    }

    private static func send(_ signal: Int32, to process: ProcessIdentity) {
        guard process.isRunning() else { return }
        kill(process.pid, signal)
    }
}
