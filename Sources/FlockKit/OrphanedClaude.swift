import Foundation

/// Claude Code processes of a service that ended without stopping them, for example after a crash.
///
/// Claude Code finishes its turn after its input closes. Resuming the session meanwhile would run the session twice.
enum OrphanedClaude {
    /// Returns once no process without a parent runs the session `id`. Kills a process that ignores `SIGTERM` for `patience`.
    static func stop(session id: String, patience: Duration = .seconds(5)) async throws {
        let result = try await AgentCLI.execute("/bin/ps", ["-xwwo", "pid=,ppid=,command="], directory: "/", timeout: 15)
        guard result.status == 0 else { throw RuntimeError("ps: command exited with status \(result.status)") }
        let orphans = processes(in: String(decoding: result.data, as: UTF8.self), session: id)
        for pid in orphans {
            kill(pid, SIGTERM)
            // A suspended process handles the termination only once it continues.
            kill(pid, SIGCONT)
        }
        let deadline = ContinuousClock.now + patience
        while orphans.contains(where: { kill($0, 0) == 0 }) {
            if ContinuousClock.now >= deadline {
                for pid in orphans { kill(pid, SIGKILL) }
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// `launchd` (process 1) adopts the processes of an ended service. A process with another parent has a live owner.
    static func processes(in table: String, session id: String) -> [pid_t] {
        table.split(separator: "\n").compactMap { line in
            let words = line.split(separator: " ")
            guard words.count > 2, words[1] == "1", words.contains("stream-json"),
                  zip(words, words.dropFirst()).contains(where: { ["--resume", "--session-id"].contains($0) && $1 == id })
            else { return nil }
            return pid_t(words[0])
        }
    }
}
