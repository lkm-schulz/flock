@testable import FlockKit
import Foundation
import Testing

struct OrphanedClaudeTests {
    /// Claude Code finishes its turn after the service that started it ends, so a resume would run the session twice.
    @Test func resumeStopsTheProcessLeftByAnEarlierService() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = directory.appending(path: "projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        try #"{"type":"user","uuid":"first","message":{"role":"user","content":"one"}}"#
            .write(to: project.appending(path: "\(id).jsonl"), atomically: true, encoding: .utf8)
        let script = directory.appending(path: "claude")
        try #"""
        #!/usr/bin/python3 -I
        import signal, sys
        if "--left" in sys.argv: signal.pause()
        input()
        print('{"type":"control_response","response":{"subtype":"success","request_id":"init"}}', flush=True)
        sys.stdin.read()
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let flags = "--input-format stream-json --left --resume"
        // The shell exits at once, which leaves its background process without a parent.
        let left = try await background("'\(script.path)' \(flags) \(id)")
        let unrelated = try await background("'\(script.path)' \(flags) \(other)")
        defer { for pid in [left, unrelated] { kill(pid, SIGKILL) } }
        let owned = Process()
        owned.executableURL = script
        owned.arguments = flags.split(separator: " ").map(String.init) + [id]
        try owned.run()
        defer { owned.terminate() }

        let agent = ClaudeRuntime(binary: script.path, environment: ["CLAUDE_CONFIG_DIR": directory.path])
        try await agent.start(directory: directory.path, resume: id) { _ in }
        #expect(kill(left, 0) == -1)
        #expect(kill(unrelated, 0) == 0)
        #expect(owned.isRunning)
        await agent.stop()
    }

    private func background(_ command: String) async throws -> pid_t {
        let result = try await AgentCLI.execute("/bin/sh", ["-c", "\(command) >/dev/null 2>&1 & echo $!"], directory: "/", timeout: 10)
        let pid = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return try #require(pid_t(pid))
    }
}
