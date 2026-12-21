import AppKit
import Foundation
import HerdrKit
import ShellKit

/// Result of a finished child process: exit status and combined stdout and stderr.
struct ProcessOutput: Sendable {
    var status: Int32
    var output: String
}

enum ProcessRunner {
    /// Runs a process to completion off the main actor. Throws when it cannot start.
    static func run(_ executable: String, _ arguments: [String]) async throws -> ProcessOutput {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            // Read before waiting, so a full pipe cannot block the child.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ProcessOutput(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }.value
    }
}

/// Failure of "Open in Terminal", shown to the user.
struct TerminalOpenError: LocalizedError {
    var errorDescription: String?
}

/// Shows a Herdr pane or tab in the user's terminal: focuses it in Herdr, then brings the terminal of a running
/// Herdr client forward, or starts a new client in the configured terminal.
@MainActor
enum TerminalOpener {
    static func open(directory: String) async throws {
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw TerminalOpenError(errorDescription: "Directory unavailable: " + directory)
        }
        let name = UserDefaults.standard.string(forKey: PreferenceKey.terminalApp) ?? ""
        let command = UserDefaults.standard.string(forKey: PreferenceKey.directoryCommand) ?? ""
        try await execute(.directory(directory, app: name, ghostty: ghosttyPath, command: command))
    }

    static func open(focus: () async throws -> Void, settings: TerminalLaunchSettings) async throws {
        try await focus()
        guard let herdr = try? HerdrExecutable.locate() else {
            throw TerminalOpenError(errorDescription: "Open in Terminal needs the herdr executable on PATH.")
        }
        let plan = TerminalLaunchPlan.make(
            settings: settings, herdr: herdr, ghostty: ghosttyPath, clientHost: await clientHost()
        )
        try await execute(plan)
    }

    private static func execute(_ plan: TerminalLaunchPlan) async throws {
        switch plan {
        case let .activate(processID):
            NSRunningApplication(processIdentifier: processID)?.activate()
        case let .run(executable, arguments):
            let result = try await ProcessRunner.run(executable, arguments)
            guard result.status == 0 else {
                throw TerminalOpenError(
                    errorDescription: "\(([executable] + arguments).joined(separator: " ")) exited with \(result.status): "
                        + result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
    }

    static var ghosttyPath: String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty")?.path
    }

    private static func clientHost() async -> Int32? {
        let apps = Set(
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier)
        )
        guard let ps = try? await ProcessRunner.run("/bin/ps", ["-axo", "pid=,ppid=,tty=,comm="]) else { return nil }
        return HerdrClientLocator.clientHost(processList: ps.output, appProcessIDs: apps)
    }
}
